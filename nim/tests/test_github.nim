## `github_read` tests: argv validation, formatting and the runner
## paths with a stubbed `gh`. Offline only: the binary is never executed.

import std/json
import std/strutils
import std/unittest

import ../src/github

proc stubRun(outputs: openArray[(string, tuple[ok: bool,
    text: string])]): GhRunner =
  ## `gh <rest...>` → recording, matched by the joined command words.
  var table: seq[(string, tuple[ok: bool, text: string])] = @[]
  for (k, v) in outputs:
    table.add((k, v))
  result = proc(argv: seq[string]): tuple[ok: bool,
      text: string] {.closure.} =
    for (k, v) in table:
      if argv.join(" ") == k:
        return v
    raise newException(ValueError, "unstubbed gh call: " & argv.join(" "))

suite "github argv":
  test "unknown commands are refused before any subprocess":
    let (ok, argv, refusal) = ghArgv("merge it", 0, "", 10)
    assert ok == false
    assert argv.len == 0
    assert "read-only" in refusal

  test "a hostile repo is refused, not escaped":
    let (ok, _, refusal) = ghArgv("pr list", 0, "o/r; rm -rf ~", 10)
    assert ok == false
    assert "owner/name" in refusal

  test "views need a positive number":
    assert ghArgv("pr view", 0, "", 10)[2].contains("positive")
    assert ghArgv("issue view", -3, "", 10)[0] == false

  test "list commands clamp the limit and ask for JSON":
    let (ok, argv, _) = ghArgv("pr list", 0, "o/r", 999)
    assert ok == true
    assert argv == @["gh", "pr", "list", "--repo", "o/r", "--limit", "50",
      "--json", ghJsonFields]

  test "a view carries its number":
    let (ok, argv, _) = ghArgv("pr diff", 12, "", 10)
    assert ok == true
    assert argv == @["gh", "pr", "diff", "12"]

suite "github_read":
  test "a list formats rows":
    let run = stubRun([("gh pr list --limit 10 --json " & ghJsonFields,
      (true, """[{"number": 7, "title": "Fix it",
        "author": {"login": "ana"}, "updatedAt": "2026-10-01T00:00:00Z",
        "url": "https://x/7"}]"""))])
    let text = ghRead(run, "pr list", 0, "", 10)
    assert "#7 Fix it — @ana (updated 2026-10-01)" in text

  test "an empty list says none open":
    let run = stubRun([("gh issue list --limit 10 --json " & ghJsonFields,
      (true, "[]"))])
    assert ghRead(run, "issue list", 0, "", 10) == "(none open)"

  test "non-JSON from gh is reported with a sample":
    let run = stubRun([("gh pr list --limit 10 --json " & ghJsonFields,
      (true, "not json at all"))])
    assert "not JSON" in ghRead(run, "pr list", 0, "", 10)

  test "a runner failure is the reply":
    let run = stubRun([("gh pr view 3", (false, "gh auth trouble"))])
    assert "gh auth trouble" in ghRead(run, "pr view", 3, "", 10)

  test "long output truncates with a terminal pointer":
    let run = stubRun([("gh pr diff 3", (true, "x".repeat(ghMaxChars + 5)))])
    let text = ghRead(run, "pr diff", 3, "", 10)
    assert "truncated at 8000 chars" in text
    assert "in a terminal" in text

type
  GhRecord = ref object
    calls: seq[seq[string]]
    ok: bool
    output: string

proc recordingRun(rec: GhRecord): GhRunner =
  result = proc(argv: seq[string]): tuple[ok: bool,
      text: string] {.closure.} =
    rec.calls.add(argv)
    (rec.ok, rec.output)

proc searchRows(): string =
  """[{"number": 7, "title": "Read Spotify playlists",
    "state": "closed", "author": {"login": "ana"},
    "updatedAt": "2026-10-01T00:00:00Z",
    "url": "https://github.com/o/r/issues/7"}]"""

suite "github issue search":
  test "issue search builds exact argv and preserves list argv":
    let rec = GhRecord(ok: true, output: searchRows())
    let tool = makeGithubTool(recordingRun(rec))
    let text = tool.fn(%*{"command": "issue search",
      "query": "  spotify playback  ", "state": "closed",
      "repo": "o/r", "limit": 999})
    assert rec.calls.len == 1
    assert rec.calls[0] == @["gh", "issue", "list",
      "--search=spotify playback", "--state", "closed", "--repo", "o/r",
      "--limit", "50", "--json",
      "number,title,state,author,updatedAt,url"], $rec.calls[0]
    assert text == "#7 [closed] Read Spotify playlists — @ana " &
      "(updated 2026-10-01) https://github.com/o/r/issues/7"
    let (ok, argv, _) = ghArgv("issue list", 0, "o/r", 10)
    assert ok == true
    assert argv == @["gh", "issue", "list", "--repo", "o/r",
      "--limit", "10", "--json", ghJsonFields]

  test "issue search maps open, closed and all states":
    for state in ["open", "closed", "all"]:
      let rec = GhRecord(ok: true, output: "[]")
      let tool = makeGithubTool(recordingRun(rec))
      discard tool.fn(%*{"command": "issue search",
        "query": "spotify", "state": state, "repo": "o/r"})
      assert rec.calls.len == 1
      assert rec.calls[0] == @["gh", "issue", "list",
        "--search=spotify", "--state", state, "--repo", "o/r",
        "--limit", "10", "--json",
        "number,title,state,author,updatedAt,url"], $rec.calls[0]

  test "issue search empty results word per state":
    for (state, expected) in [("open", "(none open)"),
        ("closed", "(none closed)"), ("all", "(none)")]:
      let rec = GhRecord(ok: true, output: "[]")
      let tool = makeGithubTool(recordingRun(rec))
      let text = tool.fn(%*{"command": "issue search",
        "query": "spotify", "state": state, "repo": "o/r"})
      assert text == expected, state & ": " & text
      if state != "open":
        assert "open" notin text, text

  test "issue search refuses invalid query or state before the runner":
    let cases = @[
      (%*{"command": "issue search", "query": "", "state": "all"},
        "An issue search needs a non-empty query."),
      (%*{"command": "issue search", "query": "   ", "state": "all"},
        "An issue search needs a non-empty query."),
      (%*{"command": "issue search", "query": "line\nbreak",
        "state": "all"},
        "The issue search query must not contain a newline."),
      (%*{"command": "issue search", "query": "x".repeat(201),
        "state": "all"},
        "The issue search query is over the 200-byte limit."),
      (%*{"command": "issue search", "query": "spotify",
        "state": "merged"},
        "The issue search state must be one of: open, closed, all."),
      (%*{"command": "issue search", "query": "spotify",
        "state": ""},
        "The issue search state must be one of: open, closed, all.")
    ]
    for (args, expected) in cases:
      let rec = GhRecord(ok: true, output: "[]")
      let tool = makeGithubTool(recordingRun(rec))
      let text = tool.fn(args)
      assert text == expected, text
      assert rec.calls.len == 0, "runner was called for " & $args
    let allowedRec = GhRecord(ok: true, output: "[]")
    let allowedTool = makeGithubTool(recordingRun(allowedRec))
    discard allowedTool.fn(%*{"command": "issue search",
      "query": "x".repeat(200), "state": "open", "repo": "o/r"})
    assert allowedRec.calls.len == 1

  test "write commands remain refused before the runner":
    for command in ["issue create", "issue close", "issue edit",
        "issue comment", "pr merge", "pr close"]:
      let rec = GhRecord(ok: true, output: "[]")
      let tool = makeGithubTool(recordingRun(rec))
      let text = tool.fn(%*{"command": command, "repo": "o/r"})
      assert text == ghRefusal, command & ": " & text
      assert "read-only" in text
      assert rec.calls.len == 0, "write ran gh: " & command
