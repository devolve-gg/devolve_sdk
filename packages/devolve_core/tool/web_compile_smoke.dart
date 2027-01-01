import 'dart:async';
import 'dart:typed_data';

import 'package:devolve_core/devolve_core.dart';

class _SmokeAuthority implements WorldModule {
  @override
  int get capacity => 4;
  @override
  int tick = 0;
  @override
  double elapsed = 0;

  @override
  void attachSink(WorldSink sink) {}
  @override
  void onJoin(int slot, String peerId) {}
  @override
  void onReconnect(int slot) {}
  @override
  void onDisconnect(int slot) {}
  @override
  void onLeave(int slot) {}
  @override
  void onInput(int slot, Uint8List bytes) {}
  @override
  void update(double seconds) {
    elapsed += seconds;
    tick++;
  }

  @override
  void dispose() {}
}

void main() {
  final instance = WorldInstance(_SmokeAuthority());
  final pair = MemoryTransportPair();
  unawaited(
    instance.runTransport(pair.b).then((_) => pair.a.close()).catchError((_) {}),
  );

  final client = WorldClient(uri: Uri.parse('wss://example.invalid'));
  final devolve = Devolve.node('http://127.0.0.1:1');
  final gameSdk = Devolve(
    game: 'at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/3k2a222222223',
  );
  gameSdk.registerDesignMode(
    label: 'Smoke Workshop',
    tools: [
      DesignTool(
        name: 'ping',
        description: 'Smoke test tool',
        handler: (_) => {'ok': true},
      ),
    ],
  );
  Future<void>.delayed(const Duration(milliseconds: 50)).then((_) {
    print(
      '${instance.worldKey} ${client.uri} ${SlotMask.ofSlot(33)} '
      '${devolve.identity.nodeUrl} ${gameSdk.publisherDid}',
    );
    return instance.close();
  });
}
