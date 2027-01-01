import 'dart:typed_data';

import 'slot_mask.dart';

/// Outbound delivery and eviction interface provided by [WorldInstance] to a
/// [WorldModule].
abstract interface class WorldSink {
  void send(Uint8List bytes, {SlotMask targets = SlotMask.all});
  void kick(int slot, [String reason = 'Removed by module']);
}

/// Game-specific simulation or relay logic running inside a [WorldInstance].
///
/// The instance owns slot allocation (`1..64`), identity-bound reconnect grace,
/// inbound/outbound rate limiting, and raw WebSocket frame routing. The module
/// owns everything above the wire (relay forwarding, 3D physics, or custom Wasm
/// referee rules).
abstract interface class WorldModule {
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
