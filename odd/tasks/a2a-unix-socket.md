# A2A over Unix sockets (in addition to loopback TCP)

Phase-2 A2A gains an optional Linux Unix-domain-socket transport beside loopback TCP. Same HTTP/JSON-RPC/SSE framing, same one-shot token, same fail-open stdio fallback.

## Specs

- S1: "me gustaría añadirle ahora la opcion de que el protocolo A2A no solo vaya por socket TCP sino tambien por linux socket" — A2A phase 2 serves over AF_UNIX stream sockets as an alternative to loopback TCP.
- S2: "Unix preferente, fallback stdio" (user decision) — `WAKU_A2A_UNIX=1` on top of `WAKU_A2A_HTTP` selects Unix; bind/connect failure falls back to the phase-1 stdio turn; with Unix off the TCP path is byte-for-byte today's.
- S3: "Dir privado en runtime/temp" (user decision) — per-spawn private directory (`waku-a2a-<rand>/s.sock`) under `$XDG_RUNTIME_DIR`, else TMPDIR; mode 0700; short path under the sockaddr_un limit; parent and child clean up on every exit path.
- S4: "Token bearer también en Unix" (user decision) — the per-spawn one-shot bearer token still guards the RPC endpoint over Unix, on top of filesystem permissions.
- S5: reuse — the same HTTP/1.1 request/SSE framing and `handleNext` run over the Unix stream unchanged; non-POSIX builds compile the transport out and keep TCP/stdio.
- S6: "Every behaviour change gets a deterministic eval" — offline pins for the Unix round-trip, gate-off byte-identity, fallback, and cleanup; rulebook green.

## Tasks

- [x] T1 (S1,S5): `a2a.nim` Unix primitives — `newA2aServerUnix`, `serveA2aUnix` (child unlinks on exit), `a2aExchangeUnix` sharing the post-connect half of `a2aExchange`, path minting in a 0700 private dir, `WAKU_A2A_UNIX`/`WAKU_A2A_SOCK` env consts; RED round-trip pins in `nim/tests/test_a2a.nim` — route: worker — commit: 5427ce9
- [x] T2 (S1,S2,S4): worker entrypoint in `nim/src/waku.nim` — when `WAKU_A2A_SOCK` is set, serve Unix (token from env as today); bind failure keeps `bound:false` and the stdio fallthrough byte-identical — route: worker — commit: 72764fe
- [x] T3 (S2,S3,S4): supervisor selection in `nim/src/supervisor.nim` — with `WAKU_A2A_UNIX=1` mint the private-dir path (injectable, beside reservePort/mintToken), pass path + token in child env, drive `a2aExchangeUnix`, defer cleanup of dir+socket on every exit; gate-off and non-graph-builder paths unchanged; pins in `nim/tests/test_supervisor.nim` — route: worker — commit: 58d1c6e
- [ ] T4 (S5,S6): design-docs note if it stays true, full sweep (affected Nim suites + rulebook), assess + independent verification — route: inline — commit: pending

## Log

- L1: user: "ok, me gustaría añadirle ahora la opcion de que el protocolo A2A no solo vaya por socket TCP sino tambien por linux socket"
- L2: design decisions by user (all recommended options): Unix preferente with stdio fallback (TCP untouched when off); private per-spawn dir under XDG_RUNTIME_DIR/TMPDIR at 0700 with cleanup; bearer token retained over Unix. Ground truth: Nim 2.4.3 std/net has bindUnix/connectUnix under posix, Socket domain AF_UNIX, accept inherits domain, sun_path under 108 bytes, no implicit unlink at bind; explorer map: handleNext/framing transport-agnostic, supervisor has no .waku home knowledge, abstract sockets cannot ride env strings.
- L3: T1-T3 landed via workers; committed as 5427ce9 (a2a unix primitives + pins), 72764fe (worker entrypoint over `WAKU_A2A_SOCK`), 58d1c6e (supervisor unix selection + cleanup defer). Stdlib traps found in triangulation: `newSocket(AF_UNIX)` defaults protocol IPPROTO_TCP (EPROTONOSUPPORT on Nim 2.4.3) — raw `posix.socket(AF_UNIX, SOCK_STREAM, 0)` + fd-overload `newSocket` used instead; `fileExists` is false for socket files (tests use `getFileInfo`). Verified: test_a2a 27/27, test_supervisor 21/21, test_cli 42/42, test_graph_builder 14/14, test_delegate 67/67, test_delegation 9/9, test_workflows 42/42, rulebook 17/17. Remaining: assess + independent verification + native review of the committed range; non-posix compile-out unexercised on this Linux host; a parent-env `WAKU_A2A_PORT` rides along in unix mode (entrypoint prefers SOCK, harmless). Push/PR remains the user's decision.
