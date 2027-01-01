// Standalone WebSocket fixture for cross-language tests.
// Run with dart run test/counter_server.dart [port].
// Prints the world URI on stdout, then exits cleanly when stdin closes
// (the test parent shuts it down without signals).
import 'dart:async';
import 'dart:io';

import 'package:devolve_realtime/devolve_realtime.dart';

import 'counter_authority.dart';

Future<void> main(List<String> args) async {
  final port = args.isEmpty ? 18790 : int.parse(args.first);
  final server = WorldServer(
    CounterAuthority(),
    simulationHz: 60,
    worldKey: 'demo-world',
  );
  await server.start(port: port, address: InternetAddress.loopbackIPv4);
  print('[serve] ${server.localUri}');
  await stdin.first;
  await server.close();
  print('[serve] closed');
}
