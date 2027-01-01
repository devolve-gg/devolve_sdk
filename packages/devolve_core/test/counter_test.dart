import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:devolve_core/devolve_core.dart';
import 'package:devolve_realtime/devolve_realtime.dart';
import 'package:test/test.dart';

import 'counter_authority.dart';

Future<void> serve(List<Object> args) async {
  final (reply, worldKey) = (args[0] as SendPort, args[1] as String);
  final server = WorldServer(
    CounterAuthority(),
    simulationHz: 60,
    worldKey: worldKey,
  );
  await server.start(port: 0, address: InternetAddress.loopbackIPv4);
  final stop = ReceivePort();
  reply.send((server.localUri.toString(), stop.sendPort));
  await stop.first;
  await server.close();
}

void main() {
  test('Alice sees Bob increment a counter across a server isolate', () async {
    final ready = ReceivePort();
    addTearDown(ready.close);
    final server = await Isolate.spawn(serve, [ready.sendPort, 'demo-world']);
    addTearDown(() => server.kill());
    final (uri, stop) = await ready.first as (String, SendPort);
    addTearDown(() => stop.send(null));

    final alice = WorldClient(uri: Uri.parse(uri));
    final bob = WorldClient(uri: Uri.parse(uri));
    addTearDown(alice.close);
    addTearDown(bob.close);
    await alice.connect();
    await bob.connect();

    final counts = alice.messages.map((bytes) {
      final players = jsonDecode(utf8.decode(bytes))['players'] as Map;
      return players.values.map((player) => player['count']).toList();
    });
    final observed = expectLater(counts, emitsThrough(unorderedEquals([0, 3])));
    for (var i = 0; i < 3; i++) {
      bob.sendBytes(utf8.encode(jsonEncode({'type': 'increment'})));
    }
    await observed;
  });
}
