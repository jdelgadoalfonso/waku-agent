## Gather git-source binders: real GitHub/GitLab scans with the
## counts the router reads. Offline only — the `gh` runner and the
## GitLab transport are recording stubs, canned rows in, honest
## unavailable text out, and the token never reaches the output.

import std/[json, strutils, unittest]

import ../src/gather
import ../src/github
import ../src/gitlab

const prRows = """[{"number":7,"title":"Fix the leak","author":{"login":"ana"},"updatedAt":"2026-12-10T01:02:03Z","url":"https://example.invalid/pr/7"}]"""
const mrRows = """[{"iid":12,"title":"Speed up sync","author":{"username":"bo"},"updated_at":"2026-12-10T01:02:03Z"},{"iid":13,"title":"Bump deps","author":{"username":"ana"},"updated_at":"2026-12-09T01:02:03Z"}]"""

type CallLog = ref object
  argv: seq[seq[string]]
  urls: seq[string]
  tokens: seq[string]

proc stubGh(log: CallLog): GhRunner =
  result = proc(argv: seq[string]): tuple[ok: bool, text: string] {.closure.} =
    log.argv.add(argv)
    if argv[1] == "pr":
      (true, prRows)
    else:
      (true, "[]")

proc stubGitlab(log: CallLog): GitlabGetFn =
  result = proc(url, token: string): tuple[ok: bool, status: int,
      text: string] {.closure.} =
    log.urls.add(url)
    log.tokens.add(token)
    if "merge_requests" in url:
      (true, 200, mrRows)
    else:
      (true, 200, "[]")

suite "gather git sources":
  test "the github binder counts rows and formats them":
    let log = CallLog(argv: @[], urls: @[], tokens: @[])
    let state = githubBinder("octo/repo", stubGh(log))()
    assert state["gh_open_prs"].getInt() == 1
    assert state["gh_open_issues"].getInt() == 0
    assert "Fix the leak" in state["gh_text"].getStr()
    assert "(none open)" in state["gh_text"].getStr()
    # The repo is pinned on every argv, never left to the cwd.
    for argv in log.argv:
      assert "--repo" in argv
      assert "octo/repo" in argv

  test "a failing gh runner is honest text with zero counts":
    let failing: GhRunner = proc(argv: seq[string]): tuple[ok: bool,
        text: string] {.closure.} =
      (false, "gh auth required: run `gh auth login`")
    let state = githubBinder("octo/repo", failing)()
    assert state["gh_open_prs"].getInt() == 0
    assert state["gh_open_issues"].getInt() == 0
    assert "unavailable" in state["gh_text"].getStr()
    assert "gh auth required" in state["gh_text"].getStr()

  test "the gitlab binder counts MRs and never prints the token":
    let log = CallLog(argv: @[], urls: @[], tokens: @[])
    let state = gitlabBinder("https://gitlab.example.com/", "sekret-token",
      "group/proj", stubGitlab(log))()
    assert state["gl_mr_open"].getInt() == 2
    assert state["gl_issue_open"].getInt() == 0
    assert "Speed up sync" in state["gl_text"].getStr()
    assert "sekret-token" notin state["gl_text"].getStr()
    assert log.tokens == @["sekret-token", "sekret-token"]
    assert log.urls[0].startsWith(
      "https://gitlab.example.com/api/v4/projects/group%2Fproj/merge_requests")

  test "unavailable gitlab is honest text with zero counts":
    let state = unavailableGitlab()()
    assert state["gl_mr_open"].getInt() == 0
    assert state["gl_issue_open"].getInt() == 0
    assert "unavailable" in state["gl_text"].getStr()

  test "gitlab HTTP errors degrade to status text at zero counts":
    let failing: GitlabGetFn = proc(url, token: string): tuple[ok: bool,
        status: int, text: string] {.closure.} =
      (true, 401, "{\"message\":\"bad token sekret-token\"}")
    let state = gitlabBinder("https://gitlab.example.com/", "sekret-token",
      "group/proj", failing)()
    assert state["gl_mr_open"].getInt() == 0
    assert state["gl_issue_open"].getInt() == 0
    assert "HTTP 401" in state["gl_text"].getStr()
    assert "sekret-token" notin state["gl_text"].getStr()

  test "non-JSON gh output degrades to unavailable at zero counts":
    let gibberish: GhRunner = proc(argv: seq[string]): tuple[ok: bool,
        text: string] {.closure.} =
      (true, "not json at all")
    let state = githubBinder("octo/repo", gibberish)()
    assert state["gh_open_prs"].getInt() == 0
    assert state["gh_open_issues"].getInt() == 0
    assert "not JSON" in state["gh_text"].getStr()
