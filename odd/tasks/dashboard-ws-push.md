# Dashboard state push over WebSockets

Live state stops polling: a WebSocket push channel carries trace events and dirty ticks to the dashboard, while the SSE execution streams (chat/graph/arenas) stay byte-identical.

## Specs

- S1: "estoy pensando en añadir un cambio al respecto y utilizar websockets" — the dashboard gains a WebSocket transport for live state updates.
- S2: "Push de estado, SSE intacto" (user scope decision) — WebSockets carry state push only (trace events + dirty ticks); the POST+SSE execution streams are untouched.
- S3: "Implantalo ahora" (user approval of the presented design) — implement the design recorded in L2.
- S4: "Every behaviour change gets a deterministic eval" — offline pins for the handshake, frame codec, push loop, and client fallback; rulebook green.

## Tasks

- [x] T1 (S1,S4): `ws.nim` RFC 6455 primitives — server `Sec-WebSocket-Accept` digest, frame encode (server unmasked), incremental frame decode (client-masked, control frames), reusing or extracting the codec Discord already speaks as a client; pins incl. the RFC accept vector and masked/unmasked round-trips — route: inline — commit: this slice
- [x] T2 (S1,S2): dashboard endpoint + loop — `GET /api/ws` upgrade in the sequential server, `defaultServe` select loop over listener + registered WS clients with per-client cursors (events push, dirty ticks, ping/reap), GatewayRig loop untouched in v1 (client falls back to polling there); loopback pins — route: inline — commit: this slice
- [x] T3 (S2): JS client in `data/static/js/` — try WebSocket, apply events like today's `pollEvents`, refresh `/api/data` on dirty ticks throttled, close on hidden tab, polling fallback when WS never opens; rulebook pins updated with the change — route: inline — commit: this slice
- [ ] T4 (S2,S4): hosted route policy entry for `/api/ws`, docs (`nim/README.md`, `docs/status.md` if made false), full sweep (affected Nim suites + rulebook + route contract), assess + independent verification — route: inline — commit: pending

## Log

- L1: user: "estoy pensando en añadir un cambio al respecto y utilizar websockets" (after establishing that dashboard state is polling — 5s `/api/data` refresh + 450ms `/api/events?cursor=` — and SSE is only for in-flight executions).
- L2: scope and design decided by user: scope option "Push de estado, SSE intacto" chosen in questionnaire; presented design approved ("Implantalo ahora"): `GET /api/ws` upgrade on the same listener, JSON messages `{type:"events",events,cursor}` (server-side cursor per client, same shape as `/api/events`) plus `{type:"dirty"}` ticks driving a throttled `/api/data` refetch; client tries WS and falls back to today's polling timers when it never opens; socket closes on hidden tab like the timers do; ping every 30s with pong-based reaping; `defaultServe` becomes a short-timeout select over listener + WS clients (HTTP requests still served sequentially between ticks; an SSE turn still pauses push while it runs, today's posture); GatewayRig loop untouched in v1 (polling fallback there); frame codec extracted/shared with the Discord client implementation (risk item 3, pinned by existing Discord WS tests). Ground truth: dashboard server is single-threaded by design (dashboard.nim:2818-2825, threaded accept is a documented follow-up); the Discord gateway already implements RFC 6455 client handshake + frames (discord.nim) incl. a hand-rolled SHA-1; JS today consumes SSE via fetch-stream, never EventSource.
