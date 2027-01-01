import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:devolve_core/devolve_core.dart';

class EchoAuthority implements WorldModule {
  @override
  int get capacity => 4;
  @override
  int tick = 0;
  @override
  double elapsed = 0;

  late WorldSink _sink;
  final Map<int, String> peers = {};

  @override
  void attachSink(WorldSink sink) => _sink = sink;
  @override
  void onJoin(int slot, String peerId) {
    peers[slot] = peerId;
    _sink.send(utf8.encode(jsonEncode({'joined': peerId, 'slot': slot})));
  }

  @override
  void onReconnect(int slot) {}
  @override
  void onDisconnect(int slot) {}
  @override
  void onLeave(int slot) => peers.remove(slot);
  @override
  void onInput(int slot, Uint8List bytes) => _sink.send(bytes);

  @override
  void update(double seconds) {
    elapsed += seconds;
    tick++;
  }

  @override
  void dispose() {}
}

Future<void> until(bool Function() done, String what) async {
  final end = DateTime.now().add(const Duration(seconds: 10));
  while (!done()) {
    if (DateTime.now().isAfter(end)) throw StateError('Timed out: $what');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<void> main() async {
  final channel = 'bc-harness-${DateTime.now().microsecondsSinceEpoch}';
  final hub = WorldInstance(EchoAuthority(), simulationHz: 20, worldKey: 'harness');
  hub.start();

  final listener = BroadcastChannelListener(channel);
  final probeFuture = BroadcastChannelTransport.connect(
    channel,
    id: 'raw-probe',
    timeout: const Duration(seconds: 15),
  );
  await Future<void>.delayed(const Duration(milliseconds: 300));
  await listener.start();
  final probe = await probeFuture;
  if (!probe.open) throw StateError('probe transport not open');
  await probe.close();
  if (probe.open) throw StateError('probe transport still open');
  print('PASS bus handshake: hello retry survived a late listener');

  final attach = listener.onConnection.listen(
    (transport) => hub.runTransport(transport, identity: transport.peerId),
  );

  final alice = WorldClient(
    uri: Uri.parse('bc://harness'),
    connector: () => BroadcastChannelTransport.connect(channel, id: 'alice'),
  );
  final bob = WorldClient(
    uri: Uri.parse('bc://harness'),
    connector: () => BroadcastChannelTransport.connect(channel, id: 'bob'),
  );
  final bobMessages = <Uint8List>[];
  bob.messages.listen(bobMessages.add);

  await alice.connect();
  await bob.connect();
  alice.sendBytes(Uint8List.fromList([0, 255, 123]));
  await until(
    () => bobMessages.any(
      (bytes) =>
          bytes.length == 3 &&
          bytes[0] == 0 &&
          bytes[1] == 255 &&
          bytes[2] == 123,
    ),
    'binary message',
  );
  print('PASS bus binary message relay: alice -> bob');

  await alice.close();
  await bob.close();
  await attach.cancel();
  await listener.close();
  await hub.close();
}
