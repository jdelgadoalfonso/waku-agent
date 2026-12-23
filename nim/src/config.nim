## Configuration — every knob is an env var, documented in `.env.example`.
##
## Phase 0 port of the `waku/config.py` subset: the `Settings` object, the
## `WAKU_*` env overrides and a small `.env` line parser. No settings
## framework: a plain object read once at startup. If you can read this file,
## you know everything the port can be configured to do so far.
##
## Phase 4b extends the loop/session subset (small_model, max_iterations,
## max_tokens, history_turns). Gateway and store switches
## (telegram, whatsapp, apple_*, semantic/episodic stores) stay Python-only
## until their phases.

import std/os
import std/strtabs
import std/strutils
import std/syncio
import std/tables

const
  defaultMaxIterations* = 10
    ## Loop guardrail (`WAKU_MAX_ITERATIONS`).
  defaultMaxTokens* = 8192
    ## Output ceiling with headroom for reasoning models (`WAKU_MAX_TOKENS`).
  defaultHistoryTurns* = 12
    ## Sliding working-memory window in turns (`WAKU_HISTORY_TURNS`).

type
  Settings* = object
    ## Where the LLM, the keys and the state directory live.
    provider*: string
      ## LLM provider id (a row in `data/providers.toml`, see `waku/loop/models.py`).
    apiKey*: string
      ## Explicit `WAKU_API_KEY` override. Empty means the provider's own
      ## key env var and default models are used.
    model*: string
      ## Explicit `WAKU_MODEL` override. Empty means the provider's
      ## default models are used.
    home*: string
      ## `WAKU_HOME`: where Waku keeps its state (memory DB, calendar,
      ## outbox, traces). Local-first means you can always look.
    smallModel*: string
      ## `WAKU_SMALL_MODEL`: cheap model for the retrieval gate and the
      ## consolidation summarizer. Empty means the provider default.
    baseUrl*: string
      ## `WAKU_BASE_URL`: global endpoint override for BYOK. Never leaks
      ## into a scoped-credentials row's own endpoint (see client.nim).
    maxIterations*: int
      ## `WAKU_MAX_ITERATIONS` (default 10): loop guardrail.
    maxTokens*: int
      ## `WAKU_MAX_TOKENS` (default 8192): output ceiling with headroom
      ## for reasoning models — a ceiling, not a target.
    historyTurns*: int
      ## `WAKU_HISTORY_TURNS` (default 12): working memory is a sliding
      ## window of the last N turns; older turns live in state.db.
    retrievalTopK*: int
      ## `WAKU_RETRIEVAL_TOP_K` (default 4): facts per gated retrieval.
    experimental*: bool
      ## `WAKU_EXPERIMENTAL`: register `delegate_task` (pi sub-agent)
      ## plus the coming-soon stubs. Trust this flag alone (never OR
      ## the env at registry time): the arena passes per-race values.
    appleTools*: bool
      ## `WAKU_APPLE_TOOLS` (macOS): Calendar/Mail/Reminders/Notes
      ## readers via osascript. First use triggers the system
      ## Automation prompts.
    ghTool*: bool
      ## `WAKU_GH_TOOL`: read-only GitHub via the `gh` CLI's own auth.
      ## Off by default on purpose: every registered tool ships in
      ## every prompt, and PR reading is maintainer capability.
    ghRepo*: string
      ## `WAKU_GH_REPO`: owner/name when a call omits it (running
      ## outside a checkout, where `gh` infers no remote).
    gitlabTool*: bool
      ## `WAKU_GITLAB_TOOL`: read-only GitLab (merge requests and issues)
      ## over the REST API. Off by default for the same reason as
      ## `ghTool`: every registered tool ships in every prompt.
    gitlabUrl*: string
      ## `GITLAB_URL`: the instance root, default `https://gitlab.com`.
      ## A self-hosted instance is the same setting with its own host;
      ## `/api/v4` is appended at request time, never stored here.
    gitlabToken*: string
      ## `GITLAB_TOKEN`: a personal access token with the `read_api`
      ## scope. Secret — never printed, never echoed by a tool.
    gitlabProject*: string
      ## `WAKU_GITLAB_PROJECT`: `owner/name` or a numeric project ID
      ## used when a call omits `project`.
    gmail*: bool
      ## `WAKU_GMAIL`: the Gmail read tools. Off by default on purpose: an
      ## untouched machine carries no mail tool in any prompt, and the
      ## token it would read (`.waku/gmail-token.json`) does not exist
      ## until the user signs in with `waku connect google`.
    gmailSend*: bool
      ## `WAKU_GMAIL_SEND`: the second, separate switch that lets
      ## `gmail_send` deliver a real email. Off, the tool drafts into
      ## `.waku/outbox/` and says plainly that nothing was sent. Turned on,
      ## it is the only place this repo can write mail in the user's name.
    googleCalendar*: bool
      ## `WAKU_GOOGLE_CALENDAR`: also insert `create_event` results into
      ## Google Calendar (`sendUpdates=none`). Off keeps the local-only
      ## result; on requires a write-consented token at
      ## `.waku/google-token.json`.
    googleCalendarId*: string
      ## `WAKU_GOOGLE_CALENDAR_ID`: calendar to insert into. Unset or
      ## blank means `primary`, matching Python's Settings.
    plugins*: seq[string]
      ## `WAKU_PLUGINS`: comma-separated enable list for the graph
      ## registry (`nim/src/graph/registry.nim`). Default triage+gather
      ## (a mirror of `graph/registry.defaultPlugins` — config cannot
      ## import the registry: triage -> app -> config would cycle).
      ## Unset or blank keeps the default; unknown names are skipped
      ## by `enabledWorkflows`, so a future third graph needs no
      ## config change to be recognized, only to be enabled.
    consolidateEvery*: int
      ## `WAKU_CONSOLIDATE_EVERY` (default 6): exchanges between memory
      ## consolidations; the dashboard shows it and doubles it as the
      ## trigger threshold.
    semanticStore*: string
      ## `WAKU_SEMANTIC_STORE`: where facts live. `sqlite` (default, zero
      ## setup), `mem0`, `zep`, `postgres` or `langmem`. Python reads the same
      ## var in `config.py` and dispatches in `waku/memory/__init__.py`.
    mem0UserId*: string
      ## `MEM0_USER_ID`: the person mem0 scopes memories to. Defaults to
      ## `waku`, and an EMPTY value falls back to the default rather than
      ## scoping the memory to "" — the Connections form writes optional
      ## fields even when you leave them blank, so `getenv(name, default)`
      ## is wrong here and Python's `env_or` is the port.
    zepUserId*: string
      ## `ZEP_USER_ID`: the person Zep scopes the graph to. Same empty-means-
      ## default rule as `mem0UserId`: a blank Connections field must fall
      ## back to `waku`, not scope the graph to "".
    episodicStore*: string
      ## `WAKU_EPISODIC_STORE`: where episodes live. `sqlite` (default, zero
      ## setup) or `obsidian` (vault files). Python reads the same var and
      ## dispatches `sqlite`/`notion`; `notion` stays an honest error here.
    obsidianVault*: string
      ## `WAKU_OBSIDIAN_VAULT`: the vault root whose `waku/episodes` folder
      ## holds the notes. Empty means no vault — the selector then answers
      ## sqlite rather than a half-wired store.
    otelEndpoint*: string
      ## `OTEL_EXPORTER_OTLP_ENDPOINT`: an OTLP collector as `host:port`
      ## (Python's `Settings.otel_endpoint`). Empty means JSONL traces
      ## only, which is the default: the exporter is opt-in and costs
      ## nothing until it is named. The port POSTs to
      ## `http://host:port/v1/traces`, so a Phoenix collector is 6006,
      ## not the 4317 the gRPC default in Python's SDK would use.

proc defaultSettings*(): Settings =
  ## Settings before any env var is read (the Python dataclass defaults).
  Settings(provider: "anthropic", apiKey: "", model: "", home: ".waku",
           smallModel: "", baseUrl: "",
           maxIterations: defaultMaxIterations,
           maxTokens: defaultMaxTokens, historyTurns: defaultHistoryTurns,
           plugins: @["triage", "gather"],
           consolidateEvery: 6, retrievalTopK: 4,
           experimental: false, appleTools: false, ghTool: false,
           ghRepo: "", gitlabTool: false,
           gitlabUrl: "https://gitlab.com", gitlabToken: "",
           gitlabProject: "",
           gmail: false, gmailSend: false,
           googleCalendar: false, googleCalendarId: "primary",
           semanticStore: "sqlite", mem0UserId: "waku",
           zepUserId: "waku", episodicStore: "sqlite", obsidianVault: "",
           otelEndpoint: "")

proc envInt(name: string, default: int): int =
  ## `int(os.getenv(name, default))` with a fallback: a non-numeric value
  ## keeps the default instead of crashing startup (Python would raise).
  let raw = getEnv(name)
  if raw.len == 0:
    return default
  try:
    return parseInt(raw)
  except ValueError:
    return default

proc envOrDefault*(name, fallback: string): string =
  ## `os.getenv(name)` that treats an EMPTY value as absent, the port of
  ## `env_or` in `waku/memory/semantic/base.py`.
  ##
  ## The Connections form writes every optional field it is shown, so
  ## leaving one blank does not omit it: it stores `NAME=''`, and
  ## `getenv(name, default)` only falls back when the variable is MISSING.
  ## A blank "User id" would then scope somebody's memory to the empty
  ## string instead of the default, and nobody would notice until the memory
  ## was gone. Found the first time a real key was saved through the
  ## dashboard — a hand-edited .env just omits the line.
  let raw = getEnv(name).strip()
  if raw.len == 0: fallback else: raw

const delegateEnvAllowList* = [
    "PATH", "HOME", "USER", "LOGNAME", "SHELL", "LANG", "LANGUAGE",
    "TERM", "TMPDIR", "TEMP", "TMP", "TZ", "EDITOR", "VISUAL",
    "DISPLAY", "WAYLAND_DISPLAY", "DBUS_SESSION_BUS_ADDRESS",
    "SSH_AUTH_SOCK", "NO_COLOR", "COLORTERM", "PI_CODING_AGENT_DIR",
    "WAKU_DELEGATE_ENV_DENY"]
  ## The session vars a delegate subprocess legitimately needs: tool
  ## lookup, home (pi's own auth/config live under it — credentials are
  ## read from ITS files, never forwarded in env), locale, terminal
  ## and display session. Prefixes `LC_*` and `XDG_*` ride along too.
  ## Everything else stays in the parent. The ONE definition (slice 9b
  ## hoist): `experimental.delegateEnv` and `run_command.runDelegateEnv`
  ## both delegate here, so the pi/auto-run spawns and the read-only
  ## terminal child share a single env policy — before the hoist each
  ## module carried its own copy and they drifted apart.

proc delegateChildEnv*(deny: string): StringTableRef =
  ## The environment a delegate child spawns with: an ALLOWLIST copy of
  ## the process env (OCR slice 9, CFGENV), minus any allowlisted names
  ## `deny` — the `WAKU_DELEGATE_ENV_DENY` list, comma-separated exact
  ## (case-sensitive) names — additionally removes. Read at call time
  ## by `liveDelegateEnv`/`runDelegateEnv`, never cached. The deny var
  ## itself is allowlisted and propagates, so a nested delegate
  ## inherits the same policy instead of silently losing it. Before
  ## slice 9 this copied the ENTIRE environment minus the deny list,
  ## forwarding every provider key and token to pi, to the auto-run
  ## python executing pi-generated code, and to run_command children.
  result = newStringTable()
  var denied: seq[string] = @[]
  for name in deny.split(','):
    if name.strip().len > 0:
      denied.add(name.strip())
  for key, value in envPairs():
    if (key in delegateEnvAllowList or key.startsWith("LC_") or
        key.startsWith("XDG_")) and key notin denied:
      result[key] = value

proc loadFromEnv*(s: var Settings) =
  ## Read the `WAKU_*` env vars into `s`, keeping the sensible default
  ## when a var is unset.
  s.provider = getEnv("WAKU_PROVIDER", "anthropic")
  s.apiKey = getEnv("WAKU_API_KEY")
  s.model = getEnv("WAKU_MODEL")
  # Blank-aware like the other defaulted strings (slice 9): the
  # Connections form writes `WAKU_HOME=''` for a blank field, and a raw
  # getenv collapsed that to `""` (state in the cwd). `loadSettings`
  # then resolves this placeholder through `resolveHome` — see there.
  s.home = envOrDefault("WAKU_HOME", ".waku")
  s.smallModel = getEnv("WAKU_SMALL_MODEL")
  s.baseUrl = getEnv("WAKU_BASE_URL")
  s.maxIterations = envInt("WAKU_MAX_ITERATIONS", defaultMaxIterations)
  s.maxTokens = envInt("WAKU_MAX_TOKENS", defaultMaxTokens)
  s.historyTurns = envInt("WAKU_HISTORY_TURNS", defaultHistoryTurns)
  s.retrievalTopK = envInt("WAKU_RETRIEVAL_TOP_K", 4)
  s.experimental = getEnv("WAKU_EXPERIMENTAL") in ["1", "true", "yes"]
  s.appleTools = getEnv("WAKU_APPLE_TOOLS") in ["1", "true", "yes"]
  s.ghTool = getEnv("WAKU_GH_TOOL") in ["1", "true", "yes"]
  s.ghRepo = getEnv("WAKU_GH_REPO")
  s.gitlabTool = getEnv("WAKU_GITLAB_TOOL") in ["1", "true", "yes"]
  # `envOrDefault`, not `getEnv`: the Connections form stores `GITLAB_URL=''`
  # when the field is left blank, and an empty host must mean gitlab.com
  # rather than the empty string.
  s.gitlabUrl = envOrDefault("GITLAB_URL", "https://gitlab.com")
  s.gitlabToken = getEnv("GITLAB_TOKEN")
  s.gitlabProject = getEnv("WAKU_GITLAB_PROJECT")
  s.gmail = getEnv("WAKU_GMAIL") in ["1", "true", "yes"]
  s.gmailSend = getEnv("WAKU_GMAIL_SEND") in ["1", "true", "yes"]
  s.googleCalendar = getEnv("WAKU_GOOGLE_CALENDAR") in ["1", "true", "yes"]
  # Read and strip raw: a blank Connections field stores `''` and must
  # mean the `primary` alias, not an empty calendar id.
  let rawCalendarId = getEnv("WAKU_GOOGLE_CALENDAR_ID").strip()
  s.googleCalendarId = if rawCalendarId.len == 0: "primary" else: rawCalendarId
  let rawPlugins = getEnv("WAKU_PLUGINS").strip()
  if rawPlugins.len > 0:
    var seen: seq[string] = @[]
    for part in rawPlugins.split(','):
      let name = part.strip()
      if name.len > 0 and name notin seen:
        seen.add(name)
    if seen.len > 0:
      s.plugins = seen
  s.consolidateEvery = envInt("WAKU_CONSOLIDATE_EVERY", 6)
  s.otelEndpoint = getEnv("OTEL_EXPORTER_OTLP_ENDPOINT")
  s.semanticStore = getEnv("WAKU_SEMANTIC_STORE", "sqlite")
  s.episodicStore = getEnv("WAKU_EPISODIC_STORE", "sqlite")
  s.obsidianVault = getEnv("WAKU_OBSIDIAN_VAULT")
  s.mem0UserId = envOrDefault("MEM0_USER_ID", "waku")
  s.zepUserId = envOrDefault("ZEP_USER_ID", "waku")

proc processEnvTable(): Table[string, string] =
  ## The live process env as the table `resolveHome` takes, built at
  ## call time (never cached: a `.env` load just before repoints it).
  result = initTable[string, string]()
  for key, value in envPairs():
    result[key] = value

proc validateLoadedSettings(s: var Settings)
  ## Forward declaration: defined beside `resolveHome` below, which
  ## is the one definition `loadSettings` resolves the home through.

proc loadSettings*(): Settings =
  ## Port of `waku/config.py` `load_settings`: read the env vars once
  ## at startup, then run the single resolve+validate pass
  ## (`validateLoadedSettings`): the state directory is resolved
  ## through `resolveHome` — the ONE home rule (WAKU_HOME, then a
  ## legacy `./.waku` holding state.db, then `~/.waku`) — and the int
  ## settings are range-checked. Before slice 9 `loadSettings`
  ## returned the raw cwd-relative `".waku"` (or `""` for a blank
  ## WAKU_HOME) while `resolveHome` sat applied only by env-write
  ## targets and key-location reporting, so the same assistant read
  ## and wrote a different state.db depending on the launch folder.
  result = defaultSettings()
  result.loadFromEnv()
  result.validateLoadedSettings()

proc parseDotenvLine*(line: string): (string, string) =
  ## Parse one `.env` line as `KEY=VALUE`.
  ##
  ## Blank lines and `#` comments return `("" , "")`, and a line without `=`
  ## is ignored the same way. Quotes around the value are stripped when they
  ## wrap the whole value (single or double). A `=` inside the value survives.
  ##
  ## Known subset vs python-dotenv: no `export KEY=v` prefixes, no
  ## `${VAR}` interpolation, no trailing comments. Documented, not planned:
  ## the registry only needs plain `KEY=VALUE` lines.
  let trimmed = line.strip()
  if trimmed.len == 0 or trimmed.startsWith("#"):
    return ("", "")
  let eq = trimmed.find('=')
  if eq <= 0:
    return ("", "")
  let key = trimmed[0 ..< eq].strip()
  var value = trimmed[eq + 1 .. ^1].strip()
  if value.len >= 2 and
      ((value[0] == '"' and value[^1] == '"') or
       (value[0] == '\'' and value[^1] == '\'')):
    value = value[1 ..< ^1]
  return (key, value)

proc findDotenv*(startDir = ""): string =
  ## Walk upward from `startDir` (default: the process working directory)
  ## looking for a `.env` file, `git`/`npm`/`pytest` style.
  ##
  ## Port of `find_dotenv(usecwd=True)` in `waku/config.py`: the walk starts
  ## where the user IS, not where the binary lives, so running `waku` from
  ## a subdirectory of a project still finds the `.env` at its root.
  ## Returns the path found, or `""` when the filesystem root is reached.
  ##
  ## Slice 9 bound: the walk stops at the CHECKOUT boundary — the first
  ## ancestor holding a `.git` (a directory in a main checkout, a file
  ## in a linked worktree, the marker `key_locations.worktreeMain`
  ## already walks to). That ancestor's own `.env` still loads; a
  ## `.env` ABOVE it never does. The old walk reached the filesystem
  ## root, so running the binary inside an untrusted extracted tree
  ## let a stranger's parent-folder `.env` set application-critical
  ## variables. Outside any checkout (no `.git` ancestor at all) the
  ## walk is unchanged, to the root.
  var dir = if startDir.len > 0: startDir else: getCurrentDir()
  while true:
    let candidate = dir / ".env"
    if fileExists(candidate):
      return candidate
    let marker = dir / ".git"
    if dirExists(marker) or fileExists(marker):
      return ""
    let parent = parentDir(dir)
    if parent == dir:
      return ""
    dir = parent

proc loadDotenvFile*(path: string, override = false) =
  ## Load `KEY=VALUE` lines from `path` into the process environment.
  ## Existing vars win unless `override` is set (same default as
  ## `python-dotenv` `load_dotenv`). Missing file is a no-op, never fatal.
  if path.len == 0:
    return
  var f: File
  if not open(f, path, fmRead):
    return
  defer: close(f)
  for line in f.lines():
    let (key, value) = parseDotenvLine(line)
    if key.len == 0:
      continue
    if override or not existsEnv(key):
      putEnv(key, value)

proc loadDotenv*(startDir = ""): string =
  ## Find the user's `.env` upward from the working directory and load it.
  ## Port of `_load_env()` in `waku/config.py`. Returns the path loaded
  ## (empty when none) so errors can say WHICH file was read.
  let found = findDotenv(startDir)
  if found.len > 0:
    loadDotenvFile(found)
  return found

type HomeChoice* = object
  ## `HomeChoice` from `waku/config.py`: where Waku keeps
  ## its state, and which rule chose it.
  path*: string
  rule*: string
    ## "WAKU_HOME", "legacy" (a folder's ./.waku) or
    ## "global" (~/.waku)

proc resolveHome*(env: Table[string, string],
                  cwd = getCurrentDir(),
                  userHome = getHomeDir()): HomeChoice =
  ## Port of `resolve_home`: WAKU_HOME wins; then a folder's
  ## ./.waku when it holds state.db and ~/.waku does not
  ## (older memory answers until it is copied); then ~/.waku,
  ## so the same assistant answers from every folder. Rule 2
  ## checks ~/.waku/state.db, not the folder: a ~/.waku
  ## holding unrelated files must not hide a person's real
  ## memory.
  let wakuHome = env.getOrDefault("WAKU_HOME", "").strip()
  if wakuHome.len > 0:
    return HomeChoice(path: wakuHome, rule: "WAKU_HOME")
  let legacy = cwd / ".waku"
  let globalHome = userHome / ".waku"
  if fileExists(legacy / "state.db") and
      not fileExists(globalHome / "state.db"):
    return HomeChoice(path: legacy, rule: "legacy")
  HomeChoice(path: globalHome, rule: "global")

proc validateLoadedSettings(s: var Settings) =
  ## The single resolve+validate pass `loadSettings` runs after the
  ## raw env read (slice 9, CFGENV). Two jobs, both at this one seam
  ## so no caller can forget either:
  ##
  ## 1. Resolve the state directory through `resolveHome` above —
  ##    including a blank `WAKU_HOME`, which `resolveHome` already
  ##    treats as unset (legacy/global). After this pass the two
  ##    definitions agree by construction: `loadSettings().home` IS
  ##    `resolveHome(...).path`, every time.
  ## 2. Range-check the int settings, falling back to the field's
  ##    default when out of range — the same error shape `envInt`
  ##    already used for unparseable values, extended to the values
  ##    that parse fine and then misbehave downstream: a
  ##    non-positive `maxIterations` emptied the agent loop, a
  ##    negative `retrievalTopK` reached SQLite `LIMIT ?` where it
  ##    means UNLIMITED, `consolidateEvery <= 0` was due every turn.
  ##    Ceilings are generous (an order of magnitude past any sane
  ##    tuning); `historyTurns = 0` keeps its documented whole-thread
  ##    sentinel (`session.nim`/`app.nim` honour it), so its floor
  ##    is 0, not 1.
  s.home = resolveHome(processEnvTable(), getCurrentDir(),
    getHomeDir()).path
  if s.maxIterations < 1 or s.maxIterations > 100:
    s.maxIterations = defaultMaxIterations
  if s.maxTokens < 1 or s.maxTokens > 1_000_000:
    s.maxTokens = defaultMaxTokens
  if s.historyTurns < 0 or s.historyTurns > 10_000:
    s.historyTurns = defaultHistoryTurns
  if s.retrievalTopK < 1 or s.retrievalTopK > 100:
    s.retrievalTopK = 4
  if s.consolidateEvery < 1 or s.consolidateEvery > 1_000:
    s.consolidateEvery = 6

proc envWriteTarget*(env: Table[string, string],
                     cwd = getCurrentDir(),
                     userHome = getHomeDir()): tuple[path: string, isHome: bool] =
  ## Port of `env_write_target`: the one `.env` every save
  ## writes to, and whether it is <home>/.env. Pure: it
  ## creates nothing. A save goes where the next start reads
  ## it first. When a `.env` is found from the working
  ## directory upward, that file wins over <home>/.env
  ## (spec 002), so a value written to the home file would
  ## be hidden by any line the project's file already
  ## holds. When no such file exists, the save goes to
  ## <home>/.env, so Waku finds it from every folder.
  let found = findDotenv(cwd)
  if found.len > 0:
    return (found, false)
  return (resolveHome(env, cwd, userHome).path / ".env", true)

let startupEnvNames* = block:
  ## `STARTUP_ENV_NAMES` from `waku/config.py`: the names
  ## set in the environment before any `.env` file was
  ## loaded (spec 013). Every `loadDotenv` keeps names
  ## that are already set, so after the files load the
  ## process environment holds their keys too — only
  ## these names count as "environment variables".
  ## Computed at import time, which is before `loadDotenv`
  ## runs in `waku.nim`.
  var names: seq[string] = @[]
  for name, value in envPairs():
    if value.len > 0:
      names.add(name)
  names
