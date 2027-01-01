import 'dart:convert';
import 'dart:typed_data';

import 'package:devolve_core/devolve_core.dart';

/// The whole game: a per-slot counter incremented by 'increment' commands.
class CounterAuthority implements WorldModule {
  final counters = <int, int>{};
  final peers = <int, String>{};
  WorldSink? _sink;

  @override
  int capacity = 8, tick = 0;

  @override
  double elapsed = 0;

  @override
  void attachSink(WorldSink sink) => _sink = sink;

  @override
  void update(double seconds) {
    elapsed += seconds;
    tick++;
  }

  void _broadcast() {
    _sink?.send(
      utf8.encode(
        jsonEncode({
          'tick': tick,
          'players': {
            for (final entry in peers.entries)
              entry.value: {'count': counters[entry.key] ?? 0},
          },
        }),
      ),
    );
  }

  @override
  void onJoin(int slot, String peerId) {
    peers[slot] = peerId;
    counters[slot] = 0;
    _broadcast();
  }

  @override
  void onReconnect(int slot) => _broadcast();

  @override
  void onDisconnect(int slot) {}

  @override
  void onLeave(int slot) {
    peers.remove(slot);
    counters.remove(slot);
    _broadcast();
  }

  @override
  void onInput(int slot, Uint8List bytes) {
    final msg = jsonDecode(utf8.decode(bytes));
    if (msg is Map && msg['type'] == 'increment') {
      counters[slot] = (counters[slot] ?? 0) + 1;
      _broadcast();
    }
  }

  @override
  void dispose() {}
}
