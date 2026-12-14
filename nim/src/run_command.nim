## Read-only terminal via an argv-only allowlist — no shell, no writes.
##
## Port shape follows `github.nim`: a closed allowlist (`runCommands*`),
## validate-then-build (`runArgv`), a single entry point (`runRead`) that
## always returns text, a live adapter over `tools.runProcess`, and
## registry wiring (`makeRunCommandTool`). Every rejection happens before
## a subprocess exists. `waku/` is frozen: no Python change here.

import std/json
import std/os
import std/strtabs
import std/strutils

import ./config
import ./tools
import ./wire

const
  runCommands* = ["cat", "git", "grep", "ls"]
    ## Sorted allowlist of argv[0]. Bare names only, resolved via PATH.
  runGitCommands* = ["diff", "log", "status"]
    ## Only read-only git subcommands.
  runGitSafeFlags* = ["--branch", "--check", "--name-only", "--oneline",
    "--porcelain", "--short", "--stat"]
    ## Closed flag set for git. Anything else is refused honestly.
  runMaxChars* = 8000
  runTimeoutSec* = 20

  runRefusal* = "Waku's terminal tool is read-only. Allowed commands: " &
    "cat, git (diff/log/status), grep, ls. It runs without a shell " &
    "(argv only) and cannot install or reach the network — " &
    "git may still refresh its own index. Do writes yourself."

type
  RunRunner* = proc(argv: seq[string], workdir: string,
      timeoutSec: int): ProcResult {.closure.}
    ## One command invocation. Tests inject recordings; the live
    ## adapter calls `runProcess` with the allowlisted delegate environment.

proc runDelegateEnv*(): StringTableRef =
  ## The environment a run_command child spawns with: the shared
  ## ALLOWLIST policy in `config.delegateChildEnv` (slice 9b hoist;
  ## deny list `WAKU_DELEGATE_ENV_DENY` read at call time, exact names).
  ## This used to be a private copy of the old full-copy-minus-deny
  ## helper — kept separate to avoid an import cycle with
  ## experimental — which drifted: slice 9 allowlisted experimental's
  ## pi/auto-run spawns while this twin still forwarded the entire
  ## parent environment (provider keys included) to every child. The
  ## shared home is `config` (stdlib-only imports), so neither module
  ## needs the other and there is exactly one env policy.
  delegateChildEnv(getEnv("WAKU_DELEGATE_ENV_DENY"))

proc canonPath*(path: string): string =
  ## Canonical form for containment: absolute, with `.`/`..` folded
  ## against the *resolved* prefix and symlinks followed component
  ## by component (CONFINE). A lexical norm is not enough:
  ## `link/../secret` where `link` points outside must resolve
  ## through the link, not beside it. A missing tail stays lexical
  ## below its deepest existing ancestor (it cannot be a symlink).
  let absPath = if isAbsolute(path): path else: getCurrentDir() / path
  var queue: seq[string] = @[]
  for part in absPath.split(DirSep):
    if part.len > 0:
      queue.add(part)
  var resolved: seq[string] = @[]
  var links = 0
  var i = 0
  while i < queue.len:
    let comp = queue[i]
    inc i
    if comp == ".":
      continue
    if comp == "..":
      if resolved.len > 0:
        resolved.setLen(resolved.len - 1)
      continue
    var candidate = "/" & (resolved & @[comp]).join($DirSep)
    var isLink = false
    try:
      isLink = getFileInfo(candidate, followSymlink = false).kind in
        {pcLinkToFile, pcLinkToDir}
    except CatchableError:
      isLink = false
    if isLink and links <= 40:
      inc links
      var target = ""
      try:
        target = expandSymlink(candidate)
      except CatchableError:
        target = ""
      if target.len > 0:
        if isAbsolute(target):
          resolved.setLen(0)
        var spliced: seq[string] = @[]
        for part in target.split(DirSep):
          if part.len > 0:
            spliced.add(part)
        for j in i ..< queue.len:
          spliced.add(queue[j])
        queue = spliced
        i = 0
        continue
    resolved.add(comp)
  result = "/" & resolved.join($DirSep)

proc isSafePath*(arg: string, baseDir: string): bool =
  ## Relative paths only, inside `baseDir` ("" = the process cwd):
  ## no absolute, no `~`, no NUL — and, since CONFINE, the canonical
  ## target (symlinks resolved) must stay under the canonical base,
  ## so `link/secret` escaping through a planted symlink is refused.
  if arg.len == 0:
    return false
  if arg.startsWith("/") or arg.startsWith("~"):
    return false
  if ".." in arg:
    return false
  if '\0' in arg:
    return false
  let root = if baseDir.len > 0: baseDir else: getCurrentDir()
  let base = canonPath(root)
  let target = canonPath(root / arg)
  result = target == base or target.startsWith(base & $DirSep)

proc isSafePath*(arg: string): bool =
  ## The one-arg spelling: containment under the process cwd.
  isSafePath(arg, getCurrentDir())

proc runArgv*(command: string, args: seq[string]): tuple[ok: bool,
    argv: seq[string], refusal: string] =
  ## Validate, then BUILD. No shell ever: `argv` goes straight to
  ## `startProcess` via `runProcess`.
  if command notin runCommands:
    return (false, @[], runRefusal)
  if command == "git":
    if args.len == 0 or args[0] notin runGitCommands:
      return (false, @[], runRefusal)
    # CONFINE: a repo's .git/config must not choose programs for us.
    # `-c` overrides outrank every config file (including includes),
    # so the fsmonitor/pager/gpg executables, ssh transport and
    # credential helpers a crafted config can name are neutralised
    # before the subcommand; --no-ext-diff/--no-textconv (inserted
    # by us, never user-supplied) stop diff.external and textconv
    # drivers. An empty `-c diff.external=` was probed and errors
    # the diff (exit 128), which is why the flag carries that load.
    var gitArgv = @["git"]
    for kv in ["core.fsmonitor=false", "core.pager=cat",
        "log.showSignature=false", "core.sshCommand=",
        "protocol.ext.allow=never", "credential.helper="]:
      gitArgv.add("-c")
      gitArgv.add(kv)
    gitArgv.add(args[0])
    if args[0] in ["diff", "log"]:
      gitArgv.add("--no-ext-diff")
      gitArgv.add("--no-textconv")
    for a in args[1 .. ^1]:
      if a.startsWith("-"):
        if a in ["-c", "-C"] or a.startsWith("--exec-path") or
            a.startsWith("--git-dir") or a.startsWith("--work-tree") or
            a.startsWith("--upload-pack"):
          return (false, @[], runRefusal & " That git flag can escape " &
            "the workspace.")
        if a notin runGitSafeFlags and not a.startsWith("--max-count"):
          return (false, @[], runRefusal & " Git flags are limited to " &
            runGitSafeFlags.join(", ") & " (+ --max-count=N).")
      elif not isSafePath(a):
        return (false, @[], "Refused path '" & a &
          "' — relative paths inside the workspace only, no .. or " &
          "absolute paths.")
    for a in args[1 .. ^1]:
      gitArgv.add(a)
    return (true, gitArgv, "")
  for a in args:
    if a.startsWith("-"):
      if '\0' in a or ".." in a:
        return (false, @[], "Refused flag '" & a &
          "' — no `..` in flags.")
      if a == "-f" or a.startsWith("-f") and a.len > 2 or
          a.startsWith("--file"):
        return (false, @[], "Refused flag '" & a &
          "' — grep file-input flags can read outside the workspace.")
      continue
    if not isSafePath(a):
      return (false, @[], "Refused path '" & a &
        "' — relative paths inside the workspace only, no .. or " &
        "absolute paths.")
  return (true, @[command] & args, "")

proc canonDir*(path: string): string =
  ## Lexical normalization plus symlink resolution when the path
  ## exists. `absolutePath` alone only joins — it never resolves `..` —
  ## so the containment check below must run on the normalized form,
  ## and on the canonical form when the directory is really there.
  let n = normalizedPath(path)
  try:
    result = expandFilename(n)
  except CatchableError:
    result = n

proc validWorkdir*(workspaceRoot, cwd: string): tuple[ok: bool, dir: string,
    refusal: string] =
  ## Pin execution inside the workspace. Empty `cwd` means the root.
  ## Relative `cwd` resolves against the root, never the process CWD.
  if '\0' in cwd or '\0' in workspaceRoot:
    return (false, "", "Refused: NUL byte in path.")
  let rawRoot = if workspaceRoot.len > 0: workspaceRoot
                else: getCurrentDir()
  let rootAbs = absolutePath(rawRoot)
  let rootNorm = normalizedPath(rootAbs)
  let rawWant = if cwd.len == 0: rootAbs
                elif isAbsolute(cwd): cwd
                else: rootAbs / cwd
  let wantNorm = normalizedPath(rawWant)
  if not dirExists(wantNorm):
    return (false, "", "The working directory '" & cwd &
      "' doesn't exist inside the workspace '" & rootNorm & "'.")
  let rootCanon = canonDir(rootNorm)
  let wantCanon = canonDir(wantNorm)
  if wantCanon != rootCanon and
      not wantCanon.startsWith(rootCanon & $DirSep):
    return (false, "", "Refused: '" & cwd &
      "' is outside the workspace '" & rootNorm &
      "'. Stay inside the workspace.")
  return (true, wantNorm, "")

proc runRead*(run: RunRunner, workspaceRoot, command: string,
    args: seq[string], cwd: string, timeoutSec: int): string =
  ## The single entry point the model reaches. Always returns text —
  ## long output truncates with a pointer to the terminal.
  let (ok, argv, refusal) = runArgv(command, args)
  if not ok:
    return refusal
  let (wok, dir, wrefusal) = validWorkdir(workspaceRoot, cwd)
  if not wok:
    return wrefusal
  # CONFINE, the arg half: `runArgv` checked paths lexically against
  # the process cwd, but the command runs in `dir` — re-check every
  # path arg canonically against the validated workdir so a symlink
  # escape (`link/secret` -> outside) is refused before a process
  # exists. Flags were already validated; git's subcommand is argv[0].
  for idx, a in args:
    if a.startsWith("-"):
      continue
    if command == "git" and idx == 0:
      continue
    if not isSafePath(a, dir):
      return "Refused path '" & a &
        "' — relative paths inside the workspace only, no .. or " &
        "absolute paths."
  let timeout = if timeoutSec <= 0: runTimeoutSec
                else: max(1, min(timeoutSec, 30))
  let res = run(argv, dir, timeout)
  if res.timedOut:
    return "The command timed out after " & $timeout &
      "s and was killed — try a smaller scope."
  if res.code != 0:
    let body = if res.stderr.strip().len > 0: res.stderr.strip()
               elif res.stdout.strip().len > 0: res.stdout.strip()
               else: "command failed"
    let snippet = body[0 ..< min(500, body.len)]
    return "command failed (exit " & $res.code & "): " & snippet
  let text = res.stdout.strip()
  if text.len > runMaxChars:
    return text[0 ..< runMaxChars] & "\n\n… truncated at " &
      $runMaxChars & " chars. Run the same command in a terminal " &
      "to read the rest."
  if text.len == 0:
    return "(no output)"
  return text

proc liveRunCommand*(argv: seq[string], workdir: string,
    timeoutSec: int): ProcResult =
  ## The live invocation. Real subprocess — never in tests (they
  ## inject `RunRunner` recordings).
  runProcess(argv, workdir, timeoutSec, runDelegateEnv())

proc makeRunCommandTool*(workspaceRoot: string): Tool =
  ## Registry wiring for `run_command`. `workspaceRoot` pins every
  ## call (`WAKU_WORKSPACE`, default `waku_workspace` at the call site).
  Tool(name: "run_command",
    description: "Run a READ-ONLY command and read its output. " &
      "command must be one of: cat, git (diff/log/status), grep, ls. " &
      "No shell, no writes, paths stay inside the workspace. " &
      "Use it to inspect files and history.",
    inputSchema: %*{"type": "object",
      "properties": {
        "command": {"type": "string",
                    "description": "one of: cat, git, grep, ls"},
        "args": {"type": "array",
                 "description": "argv without shell, e.g. [\"status\"]",
                 "items": {"type": "string"}},
        "cwd": {"type": "string",
                "description": "working dir inside the workspace; omit for root"},
        "timeout_seconds": {"type": "integer",
                            "description": "max seconds, default 20, max 30"}},
      "required": ["command"]},
    fn: proc(args: JsonNode): string =
      var cli: seq[string] = @[]
      let node = args.jget("args")
      if node.kind == JArray:
        for item in node:
          cli.add(item.getStr())
      runRead(liveRunCommand, workspaceRoot, strArg(args, "command"),
        cli, strArg(args, "cwd"), intArg(args, "timeout_seconds", 20)))
