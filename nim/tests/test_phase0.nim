## Phase 0 tests: the config defaults, the `.env` parser and the CLI
## command table. Offline only: no network calls, no `.waku/` writes.

import std/os
import std/tables
import std/unittest

import ../src/config
import ../src/waku

const wakuEnvNames = ["WAKU_PROVIDER", "WAKU_API_KEY", "WAKU_MODEL", "WAKU_HOME",
  # Not a `WAKU_*` var, but it lands in Settings the same way and the
  # snapshot has to cover it or a developer's real collector endpoint
  # would leak into the "unset" pin below.
  "OTEL_EXPORTER_OTLP_ENDPOINT", "WAKU_SEMANTIC_STORE", "MEM0_USER_ID",
  "MEM0_API_KEY", "WAKU_GOOGLE_CALENDAR", "WAKU_GOOGLE_CALENDAR_ID"]

proc saveEnv(): array[10, (string, bool, string)] =
  ## Snapshot the covered vars so tests restore, never clobber, the
  ## developer's exported environment.
  for i, name in wakuEnvNames:
    result[i] = (name, existsEnv(name), getEnv(name))

proc restoreEnv(saved: array[10, (string, bool, string)]) =
  for (name, wasSet, value) in saved:
    if wasSet:
      putEnv(name, value)
    else:
      delEnv(name)

suite "phase 0 config":
  test "loadFromEnv keeps the sensible defaults when vars are unset":
    let saved = saveEnv()
    for name in wakuEnvNames:
      delEnv(name)
    var s = defaultSettings()
    s.loadFromEnv()
    assert s.provider == "anthropic"
    assert s.apiKey == ""
    assert s.model == ""
    assert s.home == ".waku"
    assert s.otelEndpoint == "", "no collector unless one is named"
    restoreEnv(saved)

  test "OTEL_EXPORTER_OTLP_ENDPOINT names the collector, as in config.py":
    # Python: `field(default_factory=lambda: os.getenv("OTEL_EXPORTER_OTLP_ENDPOINT", ""))`.
    # The port POSTs OTLP/HTTP rather than gRPC, so the VALUE is the same
    # `host:port` but the collector is Phoenix's 6006, not the 4317 the
    # gRPC exporter would dial — `otel.nim` owns that half.
    let saved = saveEnv()
    for name in wakuEnvNames:
      delEnv(name)
    putEnv("OTEL_EXPORTER_OTLP_ENDPOINT", "localhost:6006")
    var s = defaultSettings()
    s.loadFromEnv()
    assert s.otelEndpoint == "localhost:6006"
    restoreEnv(saved)

  test "WAKU_SEMANTIC_STORE names the backend, MEM0_USER_ID the person":
    # Python: `semantic_store` from `WAKU_SEMANTIC_STORE` (config.py) and the
    # mem0 adapter's `env_or("MEM0_USER_ID", "waku")`. The BLANK case is the
    # one that matters: the Connections form writes optional fields even when
    # you leave them empty, so a bare getenv would scope somebody's memory to
    # "" and the memory would be gone with no error anywhere.
    let saved = saveEnv()
    for name in wakuEnvNames:
      delEnv(name)
    var s = defaultSettings()
    s.loadFromEnv()
    assert s.semanticStore == "sqlite", "no store named means the local one"
    assert s.mem0UserId == "waku", "and the default person"
    putEnv("WAKU_SEMANTIC_STORE", "mem0")
    putEnv("MEM0_USER_ID", "   ")
    s.loadFromEnv()
    assert s.semanticStore == "mem0"
    assert s.mem0UserId == "waku", "a blank user id is absent, not a scope"
    putEnv("MEM0_USER_ID", "jose")
    s.loadFromEnv()
    assert s.mem0UserId == "jose"
    restoreEnv(saved)

  test "WAKU_GOOGLE_CALENDAR parses truthy values and a blank id means primary":
    let saved = saveEnv()
    for name in wakuEnvNames:
      delEnv(name)
    var s = defaultSettings()
    s.loadFromEnv()
    assert not s.googleCalendar
    assert s.googleCalendarId == "primary"
    for raw in ["1", "true", "yes"]:
      putEnv("WAKU_GOOGLE_CALENDAR", raw)
      s.loadFromEnv()
      assert s.googleCalendar, raw
    for raw in ["0", "false", "no", ""]:
      putEnv("WAKU_GOOGLE_CALENDAR", raw)
      s.loadFromEnv()
      assert not s.googleCalendar, raw
    putEnv("WAKU_GOOGLE_CALENDAR_ID", "   ")
    s.loadFromEnv()
    assert s.googleCalendarId == "primary",
      "a blank calendar id is absent, not an empty id"
    putEnv("WAKU_GOOGLE_CALENDAR_ID", "team@example.com")
    s.loadFromEnv()
    assert s.googleCalendarId == "team@example.com"
    restoreEnv(saved)

  test "loadFromEnv respects every WAKU_* override":
    let saved = saveEnv()
    putEnv("WAKU_PROVIDER", "openai")
    putEnv("WAKU_API_KEY", "sk-test")
    putEnv("WAKU_MODEL", "kimi-k3")
    putEnv("WAKU_HOME", "/tmp/waku-test")
    var s = defaultSettings()
    s.loadFromEnv()
    assert s.provider == "openai"
    assert s.apiKey == "sk-test"
    assert s.model == "kimi-k3"
    assert s.home == "/tmp/waku-test"
    restoreEnv(saved)

suite "slice 9 loadSettings single resolution":
  # The two state-dir definitions (slice 9, CFGENV): `loadSettings` is
  # the choke point every startup path shares, so ITS home must agree
  # with `resolveHome` — unset, blank and explicit alike — instead of
  # the cwd-relative ".waku" the raw env read used to leave behind.
  proc savedEnv(keys: openArray[string]): seq[(string, bool, string)] =
    for name in keys:
      result.add((name, existsEnv(name), getEnv(name)))

  proc restoreSaved(saved: seq[(string, bool, string)]) =
    for (name, wasSet, value) in saved:
      if wasSet:
        putEnv(name, value)
      else:
        delEnv(name)

  proc processTable(): Table[string, string] =
    result = initTable[string, string]()
    for key, value in envPairs():
      result[key] = value

  test "loadSettings home agrees with resolveHome (unset/blank/set)":
    let saved = savedEnv(["WAKU_HOME"])
    delEnv("WAKU_HOME")
    check loadSettings().home ==
      resolveHome(processTable(), getCurrentDir(), getHomeDir()).path
    check loadSettings().home.len > 0
    putEnv("WAKU_HOME", "   ")
    check loadSettings().home ==
      resolveHome(processTable(), getCurrentDir(), getHomeDir()).path
    check loadSettings().home.len > 0
    putEnv("WAKU_HOME", "/tmp/waku-slice9-home")
    check loadSettings().home == "/tmp/waku-slice9-home"
    restoreSaved(saved)

  test "out-of-range ints fall back to defaults at load":
    let saved = savedEnv(["WAKU_MAX_ITERATIONS", "WAKU_MAX_TOKENS",
      "WAKU_HISTORY_TURNS", "WAKU_RETRIEVAL_TOP_K",
      "WAKU_CONSOLIDATE_EVERY"])
    putEnv("WAKU_MAX_ITERATIONS", "0")
    check loadSettings().maxIterations == defaultMaxIterations
    putEnv("WAKU_MAX_ITERATIONS", "-3")
    check loadSettings().maxIterations == defaultMaxIterations
    putEnv("WAKU_MAX_ITERATIONS", "999999")
    check loadSettings().maxIterations == defaultMaxIterations
    putEnv("WAKU_MAX_ITERATIONS", "7")
    check loadSettings().maxIterations == 7
    putEnv("WAKU_MAX_TOKENS", "-1")
    check loadSettings().maxTokens == defaultMaxTokens
    putEnv("WAKU_MAX_TOKENS", "0")
    check loadSettings().maxTokens == defaultMaxTokens
    putEnv("WAKU_MAX_TOKENS", "999999999")
    check loadSettings().maxTokens == defaultMaxTokens
    putEnv("WAKU_RETRIEVAL_TOP_K", "-1")
    check loadSettings().retrievalTopK == 4
    putEnv("WAKU_RETRIEVAL_TOP_K", "0")
    check loadSettings().retrievalTopK == 4
    putEnv("WAKU_CONSOLIDATE_EVERY", "0")
    check loadSettings().consolidateEvery == 6
    putEnv("WAKU_CONSOLIDATE_EVERY", "-2")
    check loadSettings().consolidateEvery == 6
    # historyTurns keeps its documented 0 = whole-thread sentinel
    # (session.nim/app.nim both honour it); negative and absurd fall back.
    putEnv("WAKU_HISTORY_TURNS", "0")
    check loadSettings().historyTurns == 0
    putEnv("WAKU_HISTORY_TURNS", "-1")
    check loadSettings().historyTurns == defaultHistoryTurns
    putEnv("WAKU_HISTORY_TURNS", "999999")
    check loadSettings().historyTurns == defaultHistoryTurns
    restoreSaved(saved)

suite "phase 0 dotenv parser":
  test "parseDotenvLine skips blanks and # comments":
    assert parseDotenvLine("") == ("", "")
    assert parseDotenvLine("   ") == ("", "")
    assert parseDotenvLine("# a comment") == ("", "")

  test "parseDotenvLine strips single and double quotes":
    assert parseDotenvLine("WAKU_PROVIDER=\"anthropic\"") ==
      ("WAKU_PROVIDER", "anthropic")
    assert parseDotenvLine("WAKU_MODEL='kimi-k3'") == ("WAKU_MODEL", "kimi-k3")
    assert parseDotenvLine("WAKU_HOME=.waku") == ("WAKU_HOME", ".waku")

  test "parseDotenvLine ignores a line without = and keeps a value with =":
    assert parseDotenvLine("just a word") == ("", "")
    assert parseDotenvLine("WAKU_URL=http://x?a=b") ==
      ("WAKU_URL", "http://x?a=b")

suite "phase 0 CLI command table":
  test "cliCommands contains all 14 command names":
    let expected = [
      "chat", "dashboard", "connections", "connect", "mcp", "voice",
      "telegram", "discord", "whatsapp", "brief", "gather", "skill",
      "evals", "capability-request",
    ]
    assert cliCommands.len == 14
    for cmd in expected:
      assert cmd in cliCommands, "missing command: " & cmd
