## Gateway supervision and the one serve loop: the supervisor rig
## (`GatewayRig` and its starters/stop/status seams, the telegram
## and Discord ticks, the idle backoff) plus `multiplexServe` --
## browser, webhook and gateway pumping on one thread. Moved
## verbatim out of `dashboard.nim` (module-split slice 4, T8);
## `dashboard.nim` imports and re-exports this module so
## `import dashboard` keeps every name it had. The live-agent
## wiring that builds a rig's turns (`gatewayAgents`,
## `liveGatewayHooks`, `checkDashboardCmd`, `serveDashboardCmd`)
## moved to `live.nim` with the live seams it calls, so this
## module imports only lower layers (`server` for `serveOne`).

import std/math
import std/nativesockets
import std/net
import std/os
import std/syncio
import std/tables
import std/times

import db_connector/db_sqlite

import ../db
import ../discord
import ../gateway
import ../integrations
import ../schedule
import ../telegram
import ../whatsapp
import ./deps
import ./server

# ---------------------------------------------------------------------------
# Gateway supervision (7d2-3) — the supervisor `dashboard.py::main` builds,
# the seams the connections panel reads, and the ONE serve loop that stands
# in for the three threads Python gives this process.
#
# Python builds `GatewaySupervisor({"telegram": start_telegram, ...},
# {key: field names for the gateway rows})`, registers its `status` as the
# status provider and its `reconcile` as the reloader, reconciles before
# `serve_forever()` and shuts down after. The port does the same with
# `gateway.nim`'s `Supervisor`, the three 7d1/7d2 starters, and
# `integrations.gatewayEnvFields` for the fields — the same registry table
# the panel renders, so a row and its fingerprint cannot drift apart.
#
# What an idle pass pays is `dashboardIdleWaitMs`, grown per empty telegram
# poll up to a ceiling (`telegramIdleWaitMs`): Python's poller waits inside
# a long-poll on its own thread, and this loop's `timeout=0` poll would
# otherwise ask Telegram four times a second all day.
#
# The three differences are all the price of one thread, all documented at
# the proc that owns them: `gatewayTick` pumps telegram's long-poll and one
# step of the Discord gateway between browser requests (Python runs both on
# daemon threads), `multiplexServe` answers the WhatsApp webhook off the
# same loop (`TakeConn`), and every take is a select with a bounded wait so
# a pass never parks. A gateway TURN still blocks the dashboard while it
# runs — the posture 8b already accepted for streaming chat turns.

const
  telegramStartingLine* = "(telegram) starting:"
    ## Python's `start_in_background` first line, printed by the wiring here
    ## (7d1's `telegramStarter` deliberately stays about the lifecycle).
  discordStartingLine* = "(discord) starting:"
    ## The same line for the Discord gateway.
  discordDialBudget* = 5
    ## Consecutive dials one supervised gateway may burn before it stops
    ## itself. `discordServe` caps a command's dials the same way; here the
    ## cap keeps a gateway that accepts and drops every session from
    ## re-dialling every pass forever, which is the same hot-loop shape
    ## that cap exists to prevent.
  discordDialBudgetLine* = "(discord) gave up after " & $discordDialBudget &
    " connections in a row — save the settings or restart the dashboard"
    ## Said once, plainly, when the budget runs out (the panel reads the
    ## stopped handle; this line says why nobody is answering).
  gatewayTickPollTimeout* = 0
    ## The dashboard's telegram long-poll, in seconds: ZERO, so a poll
    ## returns whatever Telegram already has and never holds a browser
    ## request behind a server-side wait. Python's poller thread can afford
    ## its 30 (and PTB's 10); a tick between requests cannot.
  dashboardIdleWaitMs* = 250
    ## What a pass that found nothing pays before looking again. This is the
    ## sleep that stands in for "three threads": a burst of requests is
    ## drained back-to-back (a pass that served one skips the wait), and an
    ## idle pass pays this until `telegramIdleWaitMs` grows it.
  telegramBackoffFactor* = 2
    ## How much longer each FURTHER empty telegram poll makes an idle pass
    ## wait. Python never needed it: its poller is a thread blocked in a
    ## 30-second long-poll, so an idle bot waits inside `getUpdates` instead
    ## of asking again. The dashboard's poll is `timeout=0` between browser
    ## requests, so an idle bot asks about updates four times a second all
    ## day — which is what this stops, at the cost of latency nobody
    ## notices on an idle bot (Telegram queues the update; the poll finds
    ## it).
  telegramBackoffMaxMs* = 2000
    ## The ceiling on that wait: at most one `getUpdates` every two seconds,
    ## so an idle bot spends 30 requests a minute instead of 240. The cost of
    ## the ceiling is LATENCY and never a lost message — an update that
    ## arrives is still answered, within this window. A busy bot never pays
    ## it, because any activity resets the counter.
  discordTickTimeoutMs* = 250
    ## One read of the Discord socket per pass: long enough not to spin,
    ## short enough that a heartbeat's answer is on its way within a tick.

type
  GatewayRespondFn* = proc(source: string): RespondFn {.closure.}
    ## The agent turn for one named gateway. Built ONCE per rig (Python
    ## builds its runner inside `start_in_background`) and lazily per turn:
    ## a dashboard with no keys set never builds an agent, and a build
    ## failure surfaces as the turn's error instead of a dead gateway.
  GatewayHooks* = object
    ## Everything the supervised gateways reach outside this module. A
    ## process passes the real clients; a test passes recorded ones, so
    ## `nimble test` still opens zero sockets (the Bot API, the Graph API,
    ## the Discord REST client, the gateway dial and the webhook bind are
    ## all here).
    envOf*: proc(): Table[string, string] {.closure.}
      ## The credentials, read LIVE on every call — Python's `os.environ`,
      ## the same live mapping the connections panel writes. It is a seam
      ## and not a stored `Table` for one measured reason: a Nim `Table` is
      ## a VALUE whose assignment copies its buffer, so a rig holding a copy
      ## of the panel's env would go on reading the values it was built with
      ## — saving a brand-new bot token would reconcile against the table
      ## from startup and look like nothing had happened until a restart.
      ## Returning a fresh copy per call costs one header and buys the one
      ## property that matters: it is read where the panel writes it.
    logger*: LogFn
      ## The terminal mirror both `you › …` and every failure line uses.
    respond*: GatewayRespondFn
    telegramHttp*: TelegramHttpFn
    whatsappHttp*: WhatsappHttpFn
    discordHttp*: DiscordHttpFn
    discordDial*: DiscordDialFn
    openWebhook*: proc(host: string, port: int): Socket {.closure.}
      ## The webhook bind itself, so the bind-FAILURE path (a busy port,
      ## which Python's `start_in_background` also raises) is pinnable
      ## without a socket. Nil means the real bind; it raises `OSError`
      ## when the port is taken, and the supervisor reports that as the
      ## gateway's error and rolls the save back.
    now*: DiscordNowFn
      ## The heartbeat/spend clock; nil means `epochTime()`, like
      ## `discordRun`'s own default.
    webhookHost*: string
    webhookPort*: int
      ## Where the supervised WhatsApp listener binds — Python's
      ## `("0.0.0.0", 5000)`, kept as parameters so a second gateway (or a
      ## test) can move it.
  GatewayRig* = ref object
    ## One supervised dashboard: the supervisor, the three handles it
    ## supervises, their agent turns, and the three sockets the loop owns
    ## (browser listener, webhook listener, gateway socket). A `ref` because
    ## the seams outlive the call that built them and the handles' runners
    ## are mutated by turns.
    sup*: Supervisor
    hooks*: GatewayHooks
    logger*: LogFn
    telegram*: TelegramLive
    whatsapp*: WhatsappLive
    discord*: DiscordLive
    telegramTurn*: RespondFn
    whatsappTurn*: RespondFn
    discordTurn*: RespondFn
    browser*: Socket
    webhook*: Socket
    gateway*: DiscordWire
    discordIdleMs*: int
    discordDials*: int
    telegramEmptyPolls*: int
      ## CONSECUTIVE telegram polls that ran no turn, and what the idle wait
      ## is grown from. Counted where the poll runs and cleared by any
      ## gateway activity (a turn, a webhook request, a frame off the
      ## Discord socket) — the "consecutive" part is what keeps a bot that
      ## speaks every few minutes at the base cadence.
      ##
      ## A poll that never ran (nothing configured, a stopped poller) is not
      ## counted and clears nothing: no evidence, no verdict. The browser
      ## channel is deliberately NOT activity here — it is what this loop
      ## serves, not what the bot is doing, so a person refreshing the panel
      ## must not hand the bot back its four-polls-a-second cadence. The wait
      ## is a `select` over the listeners, so their request still wakes the
      ## loop the moment it lands, whatever the window says.
    schedulerAt*: int64
      ## The last Unix second the C2b ticker ran, so the loop pays at most
      ## one store read a second instead of one per pass. A minute is the
      ## smallest interval a task can have, so a second of slack costs a
      ## due task nothing.

proc loggerOf*(hooks: GatewayHooks): LogFn =
  ## The terminal mirror, or the plain stdout default every gateway command
  ## uses (`gatewayLog(nil)` in `waku.nim`) when no seam was injected.
  if hooks.logger.isNil:
    result = proc(line: string) = echo line
  else:
    result = hooks.logger

proc gatewayReportStatus*(report: GatewayReport): IntegrationStatus =
  ## Python's handle `status()` shape (`GatewayReport` → the panel's
  ## status): `CONNECTED` when the gateway is healthy, `ERROR` plus its
  ## message otherwise. No `installedButUnconfigured` here — a gateway
  ## that never became ready says so in the message (`"starting"`).
  if report.ok:
    return IntegrationStatus(state: connected)
  return IntegrationStatus(state: error, message: report.message)

proc closeWebhook(rig: GatewayRig) =
  ## The listener goes with the handle (`server_close()` in Python, folded
  ## into the stop seam): a webhook with no server behind it would answer
  ## requests the supervisor believes are stopped.
  if rig.webhook.isNil:
    return
  try:
    rig.webhook.close()
  except CatchableError:
    discard
  rig.webhook = nil

proc closeBrowser(rig: GatewayRig) =
  ## The browser listener goes too at shutdown: the loop has already
  ## returned, and leaving the port bound would make the next start walk
  ## past it for no reason.
  if rig.browser.isNil:
    return
  try:
    rig.browser.close()
  except CatchableError:
    discard
  rig.browser = nil

proc dropGateway(rig: GatewayRig) =
  ## The Discord connection goes with its handle, for the same reason the
  ## webhook listener does. Divergence worth naming: `DiscordWire` is the
  ## protocol's transport (a recv closure, a send closure and the read
  ## buffer) and has no `close` — the socket belongs to whoever dialled it,
  ## which `liveDiscordWire` documents. So dropping the reference is all
  ## the supervisor can do here, and all it needs to: a dropped wire is
  ## never pumped again, and the next dial opens its own socket.
  rig.gateway = nil
  rig.discordIdleMs = 0

proc stopHook*(rig: GatewayRig): StopFn =
  ## The supervisor's single `stop` seam, dispatched by key over 7d1's
  ## three adapters — and the one place a stopped gateway's sockets go,
  ## which is Python's `shutdown()` closing the server it started.
  result = proc(key: string) {.closure.} =
    case key
    of "telegram":
      telegramStopFn(rig.telegram)(key)
    of "discord":
      discordStopFn(rig.discord)(key)
      rig.dropGateway()
    of "whatsapp":
      whatsappStopFn(rig.whatsapp)(key)
      rig.closeWebhook()
    else:
      discard   # an unknown key has nothing to stop, like Python's `.get`

proc statusSeam(rig: GatewayRig): StatusFn =
  ## One `statusOf` for the supervisor's `reconcile`/`status`, over the
  ## three handle adapters. A raising status becomes an error report
  ## inside `supervisorStatus`, exactly like Python's `except`.
  result = proc(key: string): GatewayReport {.closure.} =
    case key
    of "telegram": telegramStatusFn(rig.telegram)(key)
    of "discord": discordStatusFn(rig.discord)(key)
    of "whatsapp": whatsappStatusFn(rig.whatsapp)(key)
    else: raise newException(CatchableError, "unknown gateway: " & key)

proc liveWebhookBind*(host: string, port: int): Socket =
  ## The real webhook bind: `0.0.0.0:5000` by default, exactly Python's
  ## `ThreadingHTTPServer(("0.0.0.0", 5000), handler)`. Raises `OSError`
  ## when the port is busy — the failure the supervisor is built to report.
  var listener = newSocket()
  try:
    listener.setSockOpt(OptReuseAddr, true)
    listener.bindAddr(Port(port), host)
    listener.listen()
  except CatchableError:
    if not listener.isNil:
      try:
        listener.close()
      except CatchableError:
        discard
    raise
  listener

proc openWebhook(rig: GatewayRig) =
  ## Bind the supervised webhook listener: Python's
  ## `ThreadingHTTPServer(("0.0.0.0", 5000), handler)` inside
  ## `start_in_background`, with the port's own two startup lines (the
  ## third, `Ctrl-C to stop.`, belongs to the standalone command — the
  ## dashboard has its own banner). A bind failure RAISES on purpose: the
  ## supervisor reports it as that gateway's error and rolls the previous
  ## instance back, which is what its docstring promises.
  let bindFn = if rig.hooks.openWebhook.isNil: liveWebhookBind
               else: rig.hooks.openWebhook
  rig.webhook = bindFn(rig.hooks.webhookHost, rig.hooks.webhookPort)
  rig.logger(listeningLine(rig.hooks.webhookHost, rig.hooks.webhookPort))
  rig.logger(webhookUrlLine)

proc env*(rig: GatewayRig): Table[string, string] =
  ## The credentials as they are RIGHT NOW (a fresh copy of what the panel
  ## has written). Reads always go through here — see `GatewayHooks.envOf`
  ## for why the rig stores no table of its own.
  rig.hooks.envOf()

proc rigStarter(rig: GatewayRig, key: string): StarterFn =
  ## The supervisor's starter for one gateway: the gateway's own 7d1/7d2
  ## adapter plus what only this wiring can do — build the agent turn the
  ## way `start_in_background` builds its runner (a FRESH one per start),
  ## print the startup lines it prints (a starter stays about the
  ## lifecycle), and bind the webhook socket on whatsapp. `false` is
  ## Python's `None` (not configured, quietly); a raising bind is the
  ## failure the supervisor reports and rolls back.
  result = proc(): bool {.closure.} =
    let turn = rig.hooks.respond(key)
    case key
    of "telegram":
      rig.telegramTurn = turn
      if not telegramStarter(rig.telegram, rig.env(), rig.telegramTurn,
          rig.hooks.telegramHttp, rig.logger)():
        return false
      rig.telegramEmptyPolls = 0    # a fresh poller owes nobody a backoff
      rig.logger(telegramStartingLine)
      rig.logger(posture(parseAllowedIds(
        rig.env().getOrDefault("TELEGRAM_ALLOWED_USER", ""))))
      return true
    of "discord":
      if not discordStarter(rig.discord, rig.env())():
        return false
      rig.discordTurn = turn
      rig.logger(discordStartingLine)
      rig.logger(describePosture(
        parseDiscordIds(rig.env().getOrDefault("DISCORD_ALLOWED_USER", "")),
        parseDiscordIds(rig.env().getOrDefault("DISCORD_ALLOWED_CHANNEL", "")),
        rig.env().getOrDefault("DISCORD_HOME", ""),
        rig.env().getOrDefault("DISCORD_MAX_TURNS_PER_HOUR", "30")))
      return true
    of "whatsapp":
      rig.whatsappTurn = turn
      if not whatsappStarter(rig.whatsapp, rig.env(), rig.whatsappTurn,
          rig.hooks.whatsappHttp, rig.logger)():
        return false
      rig.openWebhook()
      return true
    else:
      return false

proc newGatewayRig*(hooks: GatewayHooks): GatewayRig =
  ## The supervisor `dashboard.py::main` builds: three starters, the
  ## registry's gateway fields, one stop seam — plus the three handles and
  ## the agent turns they answer with. Builds nothing and starts nothing:
  ## `reconcileHook` is the caller (Python reconciles after the port walk,
  ## so a bind failure cannot leave half a dashboard behind).
  result = GatewayRig(hooks: hooks, logger: hooks.loggerOf(),
    telegram: newTelegramLive("telegram"),
    whatsapp: newWhatsappLive("whatsapp"),
    discord: newDiscordLive("discord"),
    discordIdleMs: 0, discordDials: 0, telegramEmptyPolls: 0,
    schedulerAt: 0)
  result.telegramTurn = hooks.respond("telegram")
  result.whatsappTurn = hooks.respond("whatsapp")
  result.discordTurn = hooks.respond("discord")
  result.sup = newSupervisor(
    [("telegram", result.rigStarter("telegram")),
     ("discord", result.rigStarter("discord")),
     ("whatsapp", result.rigStarter("whatsapp"))],
    gatewayEnvFields(), result.stopHook())

proc reconcileHook*(rig: GatewayRig): GatewayHook =
  ## `supervisor.reconcile()` at startup (Python: one call, no keys, so
  ## every known starter). Reports are discarded here on purpose: the panel
  ## reads the handles themselves, and a failed gateway already says so on
  ## its own status line.
  result = proc() {.closure.} =
    var env = rig.env()
    discard rig.sup.reconcile(env, @[], rig.statusSeam())

proc reloadHook*(rig: GatewayRig): GatewayReloadFn =
  ## `_gateway_reloader`: a connections save reconciles the keys it touched
  ## and hands the statuses back, which is where `applyIntegration` turns
  ## a failed start into the save's error and a good one into health.
  result = proc(keys: seq[string]): Table[string, IntegrationStatus] =
    var env = rig.env()
    for key, report in pairs(rig.sup.reconcile(env, keys, rig.statusSeam())):
      result[key] = gatewayReportStatus(report)

proc gatewayStatusFn*(rig: GatewayRig): GatewayStatusFn =
  ## `_gateway_status_provider`: the panel's standing for one key.
  ## `false` is Python's `None` — a key with no handle, which `_status`
  ## then reads as "not proven", so a never-started gateway keeps whatever
  ## the health store says instead of claiming a connection.
  result = proc(key: string): (bool, IntegrationStatus) {.closure.} =
    let (present, report) = supervisorStatus(rig.sup, key, rig.statusSeam())
    if not present:
      return (false, IntegrationStatus())
    (true, gatewayReportStatus(report))

proc shutdownHook*(rig: GatewayRig): GatewayHook =
  ## `supervisor.shutdown()` at exit (`finally:` in Python): stop every
  ## gateway, then leave nothing bound behind.
  result = proc() {.closure.} =
    rig.sup.supervisorShutdown()
    rig.closeWebhook()
    rig.dropGateway()
    rig.closeBrowser()

proc clockOf(rig: GatewayRig): DiscordNowFn =
  ## The injected clock, or wall time — the same default `discordRun` uses,
  ## so the heartbeat cadence and the spend cap are honest in production.
  if rig.hooks.now.isNil:
    result = proc(): float = epochTime()
  else:
    result = rig.hooks.now

proc tickTelegram(rig: GatewayRig): bool =
  ## ONE `getUpdates` cycle between browser requests (Python's poller
  ## thread, one poll). Skipped when the poller is not live: unconfigured,
  ## stopped, or dead on its own token — a handle that reported itself
  ## stopped stays stopped until a `reconcile` restarts it, which is what
  ## PTB's dead poller thread does. Returns whether a TURN ran.
  ##
  ## The counter at the end is the L4 backoff: a poll that ran a turn proves
  ## the bot is not idle, so it starts over at the base cadence; a poll that
  ## found nothing (an empty `result`, a refused stranger, a retryable API
  ## error) is one piece of evidence that this bot has nothing to say. The
  ## window that evidence buys is `telegramIdleWaitMs`, read by the loop.
  if not rig.sup.running.getOrDefault("telegram", false) or
      rig.telegram.stop or not rig.telegram.running:
    return false
  let token = rig.env().getOrDefault("TELEGRAM_BOT_TOKEN", "")
  if token.len == 0:
    return false
  let turns = telegramPoll(rig.telegram, rig.hooks.telegramHttp,
    parseAllowedIds(rig.env().getOrDefault("TELEGRAM_ALLOWED_USER", "")),
    token, rig.telegramTurn, rig.logger, rig.env(),
    gatewayTickPollTimeout)
  if turns > 0:
    rig.telegramEmptyPolls = 0
  else:
    inc rig.telegramEmptyPolls
  result = turns > 0

proc endDiscordSession(rig: GatewayRig) =
  ## A gateway session that ended: the socket goes and the handle stops (so
  ## the panel stops claiming a live bot), then — unless the dial budget is
  ## spent — the handle is re-armed for the next tick's dial. That is the
  ## sequence `discordServe` runs, minus the command's exit.
  ##
  ## The budget counts CONSECUTIVE dials, and a connection that proved
  ## itself (`READY`, a message) resets it: a gateway that worked for an
  ## hour and then dropped must not inherit the debt of the connections
  ## that failed before it.
  discordStopFn(rig.discord)("discord")
  rig.dropGateway()
  if rig.discordDials >= discordDialBudget:
    rig.logger(discordDialBudgetLine)
    rig.discordDials = 0
    return
  if not rig.sup.running.getOrDefault("discord", false):
    return
  discordRearm(rig.discord, rig.env())
  rig.discord.stop = false
  rig.discord.running = true

proc tickDiscord(rig: GatewayRig): bool =
  ## ONE read of the Discord gateway between browser requests.
  ##
  ## Documented choice (the task file asked for it explicitly): the
  ## supervised gateway does NOT call `discordServe`. `discordServe` owns
  ## the socket AND blocks in its reconnect loop for the life of the
  ## process, which is right for `waku discord` and wrong here — a
  ## supervised bot that stops the dashboard from answering its own page is
  ## the one shape this port must not ship. So the dashboard pumps the wire
  ## itself, through the very seams 7d2-1/7d2-2 left open: `DiscordDialFn`
  ## to connect, `receiveDiscordEvent` to read, `discordHandleMessage` to
  ## answer. The step is the switch `discordRun` runs; the loop and the dial
  ## stay in `discord.nim`, which is where a second reader can find them.
  ##
  ## Two policies carried over: a REFUSED dial is reported once and stops
  ## the handle (a connection that never existed must read as stopped, not
  ## as "starting" forever), and a socket quiet for two missed heartbeats
  ## stops the handle too. Returns whether a TURN ran.
  if not rig.sup.running.getOrDefault("discord", false) or rig.discord.stop:
    rig.dropGateway()
    return false
  let token = rig.env().getOrDefault("DISCORD_BOT_TOKEN", "")
  if rig.gateway.isNil:
    inc rig.discordDials
    if rig.discordDials > discordDialBudget:
      rig.logger(discordDialBudgetLine)
      rig.discordDials = 0
      rig.discord.stop = true
      rig.discord.running = false
      rig.discord.ready = false
      closeRunner(rig.discord.runner)
      return false
    let (ok, wire, why) = rig.hooks.discordDial(token)
    if not ok:
      rig.logger(why)
      rig.discord.stop = true
      rig.discord.running = false
      rig.discord.ready = false
      closeRunner(rig.discord.runner)
      return false
    rig.gateway = wire
    rig.discord.running = true
    rig.discordIdleMs = 0
  let clock = rig.clockOf()
  let env = rig.env()
  let event = receiveDiscordEvent(rig.discord, rig.gateway,
    discordTickTimeoutMs)
  # Anything that came off the socket is activity for the OTHER gateways'
  # backoff too (a message, a hello, a heartbeat this loop answers): the
  # telegram counter counts "this bot is idle", and a live Discord
  # conversation is proof it is not. Only `deTimeout` — the transport said
  # nothing at all in the window — leaves it alone.
  if event.kind != deTimeout:
    rig.telegramEmptyPolls = 0
  case event.kind
  of deTimeout:
    rig.discordIdleMs += discordTickTimeoutMs
    # `discordRun` counts idle TICKS at the heartbeat interval; a tick here
    # is milliseconds, so the honest question is "two heartbeats with
    # nothing at all", which is what a dropped socket looks like.
    if rig.discord.heartbeatMs > 0 and
        rig.discordIdleMs > 2 * rig.discord.heartbeatMs:
      rig.logger(discordQuietLine)
      rig.endDiscordSession()
  of deHello:
    rig.discordIdleMs = 0
    discard discordSendJson(rig.gateway,
      discordIdentify(token, rig.discord.intents))
    rig.discord.lastHeartbeat = clock()
    discard discordSendJson(rig.gateway, discordHeartbeat(rig.discord.seq))
  of deHeartbeat:
    rig.discordIdleMs = 0
    rig.discord.lastHeartbeat = clock()
    discard discordSendJson(rig.gateway, discordHeartbeat(rig.discord.seq))
  of deReady, deAck:
    rig.discordIdleMs = 0
    rig.discordDials = 0     # this connection works: the budget is fresh
  of deStopped, deNone:
    rig.discordIdleMs = 0
  of deMessage:
    rig.discordIdleMs = 0
    rig.discordDials = 0
    result = discordHandleMessage(rig.discord, event.message,
      rig.hooks.discordHttp, token,
      parseDiscordIds(env.getOrDefault("DISCORD_ALLOWED_USER", "")),
      parseDiscordIds(env.getOrDefault("DISCORD_ALLOWED_CHANNEL", "")),
      parseRequireMention(env.getOrDefault("DISCORD_REQUIRE_MENTION", "1")),
      rig.discordTurn, rig.logger, clock(), env)
  of deReconnect:
    rig.logger(discordReconnectLine)
    rig.endDiscordSession()
  of deInvalidSession:
    rig.logger(discordReconnectLine & "session invalid (" & event.detail & ")")
    rig.endDiscordSession()
  of deClosed:
    rig.logger(discordSocketClosedLine & event.detail)
    rig.endDiscordSession()

proc gatewayTick*(rig: GatewayRig): bool =
  ## What one pass of the loop does for the gateways Python ran on threads:
  ## the telegram poll, then one step of the Discord gateway. Returns
  ## whether anything was ANSWERED (a turn ran) — the loop uses it to skip
  ## its idle wait, so a burst of messages is drained back-to-back.
  result = tickTelegram(rig) or tickDiscord(rig)

proc telegramIdleWaitMs*(emptyPolls: int): int =
  ## The window an idle pass pays after `emptyPolls` consecutive empty
  ## telegram polls: `dashboardIdleWaitMs` until the bot has said nothing
  ## once, then that wait times `telegramBackoffFactor` per further empty
  ## poll, never more than `telegramBackoffMaxMs`.
  ##
  ## Both ends of the rule live here on purpose. `tickTelegram` maintains
  ## the counter and `multiplexStep` reads the window through this function,
  ## so the cadence is one exported value a test pins, not arithmetic
  ## sprinkled through the loop. The first empty poll keeps the old cadence
  ## because a burst arrives one update at a time: the first silence is not
  ## yet idleness.
  ##
  ## The early return is the overflow guard too. The wait doubles at most
  ## until the cap, so a rig left idle for a week cannot walk an `int` off
  ## the end.
  result = dashboardIdleWaitMs
  if emptyPolls <= 1:
    return
  var ms = dashboardIdleWaitMs
  for _ in 1 ..< emptyPolls:
    if ms >= telegramBackoffMaxMs:
      return telegramBackoffMaxMs
    ms = ms * telegramBackoffFactor
  result = min(ms, telegramBackoffMaxMs)

proc idleWaitMs*(rig: GatewayRig): int =
  ## The window THIS pass's wait pays, read from the rig as it is now — the
  ## same live read `liveSeams` documents for the webhook listener, because
  ## the counter moves while the loop is running and the wait must not be
  ## the window a pass started with.
  telegramIdleWaitMs(rig.telegramEmptyPolls)

# ── the one loop ──────────────────────────────────────────────────────

type
  LoopStepFn* = proc(srv: var DashboardServer): bool {.closure.}
    ## "Serve whatever is waiting on this channel, if anything": `true`
    ## means a request was served. The browser channel takes one connection
    ## and answers it through `serveOne`; the webhook channel takes one and
    ## answers it through whatsapp's door. Both take it through a
    ## `TakeConn`, which is what keeps this loop testable with no socket.
  MultiplexSeams* = object
    ## The three halves of the loop, injected so `multiplexPass` is
    ## pinnable offline: nil means "nothing on this channel", which is what
    ## a dashboard with no webhook and no browser request looks like.
    browser*: LoopStepFn
    webhook*: LoopStepFn
    wait*: proc(timeoutMs: int) {.closure.}
      ## What a pass that found nothing pays before looking again, with the
      ## window it has to pay AS an argument: the loop decides how long (the
      ## idle telegram backoff) and the seam only waits. That split is what
      ## keeps the cadence injectable — a test records the windows instead of
      ## sleeping through them — and it is why the production half is still
      ## `waitForListener` over the two real listeners.

proc takeConn*(listener: Socket): TakeConn =
  ## The dashboard's `TakeConn`: a select-based take, so "nothing waiting
  ## right now" is an answer instead of a park. This is the seam
  ## `serveWhatsapp` documents as "the dashboard injects a select-based
  ## take" — `selectRead` over the listener's descriptor answers in zero
  ## milliseconds and leaves the loop's own wait to bound the idle case.
  result = proc(): (bool, Socket) {.closure.} =
    if listener.isNil:
      return (false, nil)
    var handles: seq[SocketHandle] = @[listener.getFd()]
    if selectRead(handles, 0) == 0:
      return (false, nil)
    var client: Socket
    try:
      listener.accept(client)
    except OSError:
      return (false, nil)   # a client that hung up between the two
    return (true, client)

proc serveWebhookRequest*(rig: GatewayRig, client: Socket) =
  ## ONE Meta webhook request, answered through whatsapp's own door —
  ## verification, signature, the 200-before-the-turn order and the turn
  ## policy all stay in `whatsapp.nim`. A verb that does not parse answers
  ## 404, the shape `serveWhatsapp` itself uses.
  ##
  ## Documented choice: this half of the loop calls `serveWhatsappRequest`,
  ## not `serveWhatsapp`. `serveWhatsapp` is the standalone command's
  ## blocking accept loop — it prints its banner, owns `running` from bind
  ## to exit and only returns when the handle is stopped, so a supervisor
  ## re-entering it per pass would re-print the banner every pass and leave
  ## the panel reading "stopped" between requests. `TakeConn` is still the
  ## seam connections arrive through, so the wire contract stays one thing.
  let req = readWhatsappRequest(client)
  if req.verb.len == 0:
    writeWhatsappResponse(client, 404, "{}")
    return
  let env = rig.env()
  proc write(status: int, body: string) =
    writeWhatsappResponse(client, status, body)
  discard serveWhatsappRequest(req,
    env.getOrDefault("WHATSAPP_VERIFY_TOKEN", ""),
    env.getOrDefault("WHATSAPP_APP_SECRET", ""),
    env.getOrDefault("WHATSAPP_ALLOWED_PHONE", ""),
    env.getOrDefault("WHATSAPP_TOKEN", ""),
    env.getOrDefault("WHATSAPP_PHONE_NUMBER_ID", ""),
    rig.hooks.whatsappHttp, rig.whatsappTurn, rig.logger, env,
    live = rig.whatsapp, write = write)

proc browserStep*(listener: Socket): LoopStepFn =
  ## The browser channel: one accepted connection through `serveOne`,
  ## closed exactly like `defaultServe` closes it (including the swallow —
  ## one bad request must not take the loop down). A WebSocket upgrade
  ## is kept, not closed: `serveOne` registers it in `srv.wsClients`
  ## and returns true, and `multiplexPass` ticks that list once per
  ## pass, so the live `waku dashboard` loop pushes live state the
  ## same way `defaultServe` does.
  let take = takeConn(listener)
  result = proc(srv: var DashboardServer): bool {.closure.} =
    let (got, client) = take()
    if not got:
      return false
    var keep = false
    try:
      keep = serveOne(srv, client, allowWs = true)
    except CatchableError:
      discard
    if not keep:
      try:
        client.close()
      except CatchableError:
        discard
    return true

proc webhookStep*(rig: GatewayRig): LoopStepFn =
  ## The webhook channel: one accepted connection through whatsapp's door,
  ## skipped entirely while no webhook is bound (the row is off).
  result = proc(srv: var DashboardServer): bool {.closure.} =
    if rig.webhook.isNil:
      return false
    let (got, client) = takeConn(rig.webhook)()
    if not got:
      return false
    try:
      rig.serveWebhookRequest(client)
    except CatchableError:
      discard   # a client that hung up mid-request: serve the next one
    try:
      client.close()
    except CatchableError:
      discard
    return true

proc waitForListener*(listeners: seq[Socket],
                      timeoutMs = dashboardIdleWaitMs) =
  ## Block until one of `listeners` has a connection waiting or the window
  ## closes — the bounded wait an idle pass pays, and the one place this
  ## loop blocks at all. `selectRead` prunes the list down to the ready
  ## descriptors, which is exactly the question ("is anyone there?") the
  ## loop asks after a pass found nothing. An empty list sleeps the window:
  ## with no listener bound there is nothing to watch.
  ##
  ## The window grows while an idle bot backs off (`telegramIdleWaitMs`), and
  ## that costs a browser request nothing: the select returns the moment a
  ## descriptor is ready, so the window bounds how often Telegram is asked,
  ## never how long a person waits for their page.
  var handles: seq[SocketHandle] = @[]
  for listener in listeners:
    if not listener.isNil:
      handles.add(listener.getFd())
  if handles.len == 0:
    sleep(timeoutMs)
    return
  discard selectRead(handles, timeoutMs)

proc liveSeams*(srv: var DashboardServer, rig: GatewayRig): MultiplexSeams =
  ## The process's three halves: bind the browser listener (the port walk
  ## already chose a free port, like `defaultServe`), take webhook requests
  ## off the rig's own listener, and wait on both when a pass found
  ## nothing. The wait reads the rig as it is NOW, because a connections
  ## save can bind the webhook listener long after this ran.
  var listener = newSocket()
  listener.setSockOpt(OptReuseAddr, true)
  listener.bindAddr(Port(srv.port), srv.host)
  listener.listen()
  rig.browser = listener
  result = MultiplexSeams(
    browser: browserStep(listener),
    webhook: webhookStep(rig),
    wait: proc(timeoutMs: int) {.closure.} =
      waitForListener(@[listener, rig.webhook], timeoutMs))

proc multiplexPass*(srv: var DashboardServer, rig: GatewayRig,
                     seams: MultiplexSeams): bool =
  ## ONE pass of the loop, in the order the port cares about: the browser
  ## first (a person waiting on the page is served before a gateway asks
  ## its own network), then the webhook, then the gateways. Returns whether
  ## the pass found anything to do.
  ##
  ## A webhook request clears the telegram backoff BEFORE the gateways are
  ## asked, because a message arriving on the webhook is the clearest proof
  ## there is that this person is talking to the bot right now — the empty
  ## poll that follows in the same pass is then the first of a new count.
  result = false
  if not seams.browser.isNil and seams.browser(srv):
    result = true
  if not seams.webhook.isNil and seams.webhook(srv):
    result = true
    rig.telegramEmptyPolls = 0
  if rig.gatewayTick():
    result = true
  # The push clients ride the pass like the gateways do: once per
  # pass, after everything that could have produced a trace event.
  # A tick with no clients registered is a no-op, and the reply
  # cadence is bounded by the idle wait between passes.
  wsTick(srv, nowMonoMs())

proc experimentalOn(env: Table[string, string]): bool =
  ## The experimental switch as the loop reads it. `applySettings` writes
  ## this key into `srv.deps.env` — the same live table the gateway rig
  ## reads — so a save in the panel is the next pass's answer, and the
  ## three spellings are the ones `loadSettings` accepts.
  env.getOrDefault("WAKU_EXPERIMENTAL", "") in ["1", "true", "yes"]

proc schedulerTick(srv: DashboardServer, rig: GatewayRig) =
  ## C2b: the dashboard's half of the ticker. Off, this costs one table
  ## lookup and touches nothing else — no store, no clock, no spawn. On,
  ## it is at most one tick a second, and every line the gate answers (a
  ## fired brief's reply, or the tick's own failure) goes to the log
  ## mirror `you › …` already uses. A store that will not open is one
  ## more log line: this hook must never be why the loop stops.
  let experimental = experimentalOn(srv.deps.env)
  if srv.deps.home.len == 0 or not experimental:
    return
  let now = getTime().toUnix()
  if now <= rig.schedulerAt:
    return
  rig.schedulerAt = now
  var db: DbConn
  try:
    db = connectDb(srv.deps.home)
    for line in tickIfDue(db, experimental, now):
      rig.logger("scheduler · " & line)
  except CatchableError as exc:
    rig.logger("scheduler · tick failed: " & exc.msg)
  finally:
    closeDbQuietly(db)

proc multiplexStep*(srv: var DashboardServer, rig: GatewayRig,
                    seams: MultiplexSeams): bool =
  ## One iteration of `multiplexServe`, including the wait rule: a pass that
  ## found something goes straight round again (a burst of requests or of
  ## queued messages is drained back-to-back), and a pass that found
  ## nothing pays the bounded wait — which is `idleWaitMs`, so the poll
  ## cadence backs off while nothing is happening and returns to the base
  ## cadence the moment something does. Returns whether the pass did
  ## anything — the loop ignores it, a test reads it.
  ##
  ## C2b: the idle half is where a due brief runs, never ahead of a
  ## request that is already waiting. A fired brief blocks this pass while
  ## its worker runs, the same posture `multiplexServe` already accepts for
  ## a gateway turn; the tick is wrapped by `schedulerTick`, so a broken
  ## store or a raising spawn is a log line and the next pass runs.
  if multiplexPass(srv, rig, seams):
    return true
  srv.schedulerTick(rig)
  if not seams.wait.isNil:
    seams.wait(rig.idleWaitMs())
  return false

proc multiplexServe*(srv: var DashboardServer, rig: GatewayRig,
                     seams: MultiplexSeams) =
  ## The accept loop that stands in for Python's `serve_forever()` plus
  ## its three gateway threads. One pass at a time, one thread, no
  ## scheduler: a gateway TURN still blocks the loop while it runs, which
  ## is the posture 8b already accepted for streaming chat turns.
  while true:
    discard multiplexStep(srv, rig, seams)

proc serveFn*(rig: GatewayRig): ServeFn =
  ## The `ServeFn` `runDashboardCmd` is handed: the one loop, with the
  ## process's real sockets bound here and nowhere else.
  result = proc(srv: var DashboardServer) {.closure.} =
    multiplexServe(srv, rig, liveSeams(srv, rig))
