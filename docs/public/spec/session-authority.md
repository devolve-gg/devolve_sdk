# WorldAuthority — the interface contract

`WorldAuthority` and `WorldSink` (`packages/devolve_realtime/lib/src/client/world_authority.dart`)
form the entire boundary between the transport kernel (`WorldHub`) and a game's
authoritative logic (in production, `WasmWorldAuthority` hosting a sandboxed Wasm
module). `WorldHub` owns sockets, slots `1..64`, `15 s` DID-bound reconnect grace,
inbound rate limits, and `SlotMask` fan-out; the authority owns 100% of message
semantics.

```dart
abstract interface class WorldSink {
  void send(Uint8List bytes, {SlotMask targets = SlotMask.all});
  void kick(int slot, [String reason = 'Removed by authority']);
}

abstract interface class WorldAuthority {
  int get capacity;
  int get tick;
  double get elapsed;
  void attachSink(WorldSink sink);
  void onJoin(int slot, String peerId);
  void onReconnect(int slot);
  void onDisconnect(int slot);
  void onLeave(int slot);
  void onInput(int slot, Uint8List bytes);
  void update(double seconds);
  void dispose();
}
```

## Method reference

### `int get capacity`
Maximum simultaneous slots (`1..64`, validated at `WorldHub` construction).
Each peer occupies one slot, including spectators. The game authority assigns
roles and enforces which actions each role can take.
Fresh joins beyond `capacity` are closed immediately with `1008 Session is full`.

### `void attachSink(WorldSink sink)`
Called once by `WorldHub` in its constructor. The authority calls `sink.send` to emit a binary frame, optionally scoped by a
64-slot `SlotMask`. It can call `sink.kick(slot)` to evict a player with `1008`.

### `void onJoin(int slot, String peerId)`
A brand-new player was seated at `slot` (`1..64`). `peerId` is the player's
verified ATProto DID (`did:plc:...`), or `p1`, `p2`, ... on unauthenticated local
dev transports. `WorldHub` sends zero automatic frames on connect.

### `void onReconnect(int slot)`
An existing player attached a new socket while their slot was still reserved.
Their `slot` is unchanged; the authority may unicast current state to
`SlotMask.ofSlot(slot)`.

### `void onDisconnect(int slot)`
The player's socket closed abruptly (`closeCode != 1000`). Their `slot` remains
reserved for `resumeGrace` seconds.

### `void onLeave(int slot)`
The player is gone for good (clean `1000` close, `resumeGrace` expiry, or `sink.kick`).
The `slot` is freed after this call.

### `void onInput(int slot, Uint8List bytes)`
Inbound payload bytes after per-peer `120 packets/s` and `64 KiB` checks. The
transport encodes inbound WebSocket text as UTF-8 before delivery.

### `void update(double seconds)` & `void dispose()`
`update` advances the fixed-step clock (`1 / simulationHz`, catch-up clamped to
`0.1 s`). `dispose` is called once when `hub.close()` tears down the world.

*Generated from `packages/devolve_realtime/lib/src/client/world_authority.dart` and
`packages/devolve_realtime/lib/src/client/world_hub.dart`.*
