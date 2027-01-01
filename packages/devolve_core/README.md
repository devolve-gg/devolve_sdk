# devolve_core — Devolve Player & Engine SDK

Player facade for browsers and native games (`dart compile js` / `dart compile wasm` / Dart VM):

- `package:devolve_core/engine.dart` — zero-opinion realtime kernel (`WorldHub`, `WorldAuthority`, `WorldSink`, `SlotMask`, 15 s DID-bound reconnect grace, inbound rate limits with stall burst credit, `GameConnection`, `MemoryTransportPair`, and `BroadcastChannelTransport`).
- `package:devolve_core/devolve_core.dart` — player barrel: everything above plus `WorldClient` (pure-bytes `messages` stream with pre-listener initial-frame buffering and auto-reconnect), conditional native/web WebSocket adapters, `AgentChannel` (MCP Design Mode client), `WorldInvite`, and the `Devolve` facade (`devolve.worlds.join(...)` and `devolve.identity.ensureGuest()` with ES256 device recovery keys and guest record migration — see [`docs/content/reference/identity.md`](../../docs/content/reference/identity.md)).

The world engine and transports live in `package:devolve_realtime/engine.dart`. Games that only need the realtime client can import `package:devolve_realtime/client.dart`. Both entry points support native Dart, web JS and web Wasm.
