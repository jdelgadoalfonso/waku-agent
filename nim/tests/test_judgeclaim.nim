## OCR slice 6 CLAIMSPERSIST pin for the in-process judge claim ledger:
## successful claims older than the repeat window are pruned on the
## next claim instead of growing for the life of the process.
## Offline only: crafted turns, injected judge calls.

import std/json
import std/os
import std/unittest

import ../src/turn_evals

proc judgeHome(name: string): string =
  result = getTempDir() / name
  if dirExists(result):
    removeDir(result)
  createDir(result)

proc turnJson(turnId: string): JsonNode =
  %*{"turn_id": turnId, "ts": "2026-10-05T10:00:00+00:00",
    "user_message": "do it", "reply": "did it", "events": []}

proc fakeJudge(): JudgeCallFn =
  proc(prompt, model: string): JsonNode {.closure.} =
    %*{"text": """{"addresses_question": 9, "grounded": 3, "reason": "ok"}""",
       "in": 10, "out": 5}

suite "OCR slice 6 judge claim pruning":
  test "expired claims are pruned on the next claim":
    let home = judgeHome("waku-judge-prune")
    discard judgeTurn(home, turnJson("t_1111aaaa"), newJArray(), fakeJudge(),
      "m", "prov", "2026-10-06T12:00:00+00:00")
    assert recentJudgeCount() == 1
    discard judgeTurn(home, turnJson("t_2222bbbb"), newJArray(), fakeJudge(),
      "m", "prov", "2026-10-06T13:00:00+00:00")
    assert recentJudgeCount() == 1,
      "the hour-old claim must be pruned, not kept for the process life"
    discard judgeTurn(home, turnJson("t_3333cccc"), newJArray(), fakeJudge(),
      "m", "prov", "2026-10-06T13:00:30+00:00")
    assert recentJudgeCount() == 2,
      "claims inside the window are kept"
    removeDir(home)
