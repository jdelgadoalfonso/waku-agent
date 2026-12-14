## Skill compiler — validated graph → .so in a child process (T3).
##
## compileSkillGraph validates the manifest (skillgraph is the security
## boundary), generates the Nim source (skillgen's fixed template), and
## runs `nim c --app:lib` as a child process with a timeout and a minimal
## environment — the child never inherits the parent's secrets.
## The run itself is the shared `procrun` seam (OCR slice 4): the
## child's combined output drains WHILE it runs (S11: reading only
## after exit lets a child that writes more than the pipe buffer
## block forever, misreported as a "compile timeout"), the capture
## keeps the bounded tail below so a compiler that never stops
## writing cannot exhaust memory, and the post-exit drain is
## budget-bounded so a chatty grandchild holding the pipe cannot
## stall the parent after the compiler is already gone.
## Every failure is an error result, never a raise into the caller's turn.

import std/json
import std/os
import std/strtabs
import std/strutils

import ../procrun
import ./skillgraph
import ./skillgen

const defaultTimeoutMs* = 60_000
  ## One minute is generous for a single-file template compile; a child
  ## still running past it is killed, never waited on forever.

const maxCapturedOutputBytes* = 16 * 1024
  ## How much of the child's output an error message may carry: the last
  ## 16 KB. A real error dump is far smaller and its tail is the part that
  ## names the failure; a hostile compiler gets a fixed budget, not the heap.

type
  SkillCompileResult* = object
    ok*: bool
    soPath*: string
    error*: string

proc boundedText(res: ProcRunResult): string =
  ## What an error message may quote. The marker is part of the shape: an
  ## error that silently stops mid-line would look like the whole story.
  let tail = res.stdout.strip()
  if res.stdoutTruncated:
    result = "[compiler output truncated: kept the last " &
      $maxCapturedOutputBytes & " of " & $res.stdoutTotal &
      " bytes]\n" & tail
  else:
    result = tail

proc minimalEnv(): StringTableRef =
  ## The child's whole environment: PATH so nim can find its own tools
  ## (cc, ld), HOME so nim can resolve its per-user config/cache, and
  ## nothing else — no API keys, no WAKU_* secrets ride into the compile.
  result = newStringTable(modeCaseSensitive)
  result["PATH"] = getEnv("PATH")
  result["HOME"] = getEnv("HOME")

proc compileSkillGraph*(manifest: JsonNode, workDir: string,
                        nimExe: string = "",
                        timeoutMs: int = defaultTimeoutMs):
    SkillCompileResult =
  ## Validate, generate, compile. `nimExe` empty means "find nim on PATH";
  ## an explicit path is used as-is (the tests inject fake compilers).
  ## Success: ok true + the .so path. Any failure: ok false + the reason,
  ## and no .so left behind for a failed compile.
  var graph: SkillGraph
  try:
    graph = validateSkillGraph(manifest)
  except SkillGraphError as exc:
    return SkillCompileResult(error: exc.msg)

  let nim = if nimExe.len > 0: nimExe else: findExe("nim")
  if nim.len == 0:
    return SkillCompileResult(
      error: "nim compiler not found on PATH: skills stay in text mode")

  try:
    createDir(workDir)
  except OSError as exc:
    return SkillCompileResult(error: "cannot create work dir: " & exc.msg)

  # The child runs with `workDir` as its working directory, so every path
  # handed to it must be absolute: a relative one resolves inside the work
  # dir, where the parent never wrote the source. The dashboard's default
  # home is ".waku", and the live smoke hit exactly this shape -
  # "cannot open '.waku/skills-build/…/greeter.nim'" — because the test
  # suites always used temp-dir absolute homes.
  let absWorkDir = absolutePath(workDir)
  # Nim refuses a source file whose stem is not an identifier, so a skill
  # slug like `weekly-brief` must compile from `weekly_brief.nim`: the
  # manifest name (and the .so stem) keep the real slug, only the temp
  # source stem is sanitized. Matches the test workaround in
  # tests/test_skill_tasks.nim.
  let nimFile = absWorkDir / graph.name.replace("-", "_") & ".nim"
  let soFile = absWorkDir / graph.name & ".so"
  try:
    writeFile(nimFile, generateSkillNim(graph))
  except IOError as exc:
    return SkillCompileResult(error: "cannot write generated source: " & exc.msg)

  let args = @["c", "--app:lib", "--panics:off", "--hints:off",
               "-o:" & soFile, nimFile]
  # One seam, merged stderr, tail capture at this module's bound:
  # concurrent drain while the compiler runs, deadline kill with
  # bounded reap, and a post-exit drain that a chatty grandchild
  # cannot extend past its budget.
  let res = runProc(@[nim] & args, workdir = workDir,
    env = minimalEnv(), timeoutMs = max(0, timeoutMs),
    maxOutputBytes = maxCapturedOutputBytes,
    mergeStderr = true, keepTail = true)
  if res.spawnError.len > 0:
    return SkillCompileResult(
      error: "cannot start compiler: " & res.spawnError)
  let code = res.code

  if res.timedOut:
    if fileExists(soFile):
      removeFile(soFile)
    return SkillCompileResult(
      error: "compile timeout after " & $timeoutMs & "ms: child killed")
  let output = boundedText(res)
  if code != 0:
    if fileExists(soFile):
      removeFile(soFile)
    return SkillCompileResult(
      error: "compiler exited " & $code & ": " & output)
  if not fileExists(soFile):
    return SkillCompileResult(
      error: "compiler exited 0 but produced no .so: " & output)
  result = SkillCompileResult(ok: true, soPath: soFile)
