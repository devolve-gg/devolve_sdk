/// The Devolve world kernel: slot management (`1..64`), identity-bound
/// reconnect grace, targeted raw WebSocket routing ([SlotMask], [WorldSink],
/// [WorldModule], [WorldInstance]), stock relay ([RelayWorldModule]), and
/// transports (in-memory & BroadcastChannel).
///
/// No `dart:io`, Flutter, renderer, or game-specific framing — compiles for
/// browsers (JS and Wasm) and native Dart.
library;

export 'package:devolve_worlds/devolve_worlds.dart';

export 'src/client/connection.dart';
export 'src/client/slot_mask.dart';
export 'src/client/world_module.dart';
export 'src/client/world_instance.dart';
export 'src/relay_world_module.dart';
export 'src/client/memory_transport.dart';
export 'src/client/broadcast_channel.dart';
