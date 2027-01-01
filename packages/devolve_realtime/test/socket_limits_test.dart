import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_realtime/devolve_realtime.dart';
import 'package:test/test.dart';

Future<({HttpServer server, WebSocket client, ServerWebSocketConnection conn})>
_pair({int maxMessageBytes = 64 * 1024, int maxMessagesPerSecond = 60}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final serverConn = Completer<ServerWebSocketConnection>();
  server.listen((req) async {
    final ws = await WebSocketTransformer.upgrade(req);
    final conn = ServerWebSocketConnection(
      ws,
      maxMessageBytes: maxMessageBytes,
      maxMessagesPerSecond: maxMessagesPerSecond,
    );
    conn.start();
    serverConn.complete(conn);
  });
  final client = await WebSocket.connect('ws://127.0.0.1:${server.port}/');
  client.listen((_) {});
  final conn = await serverConn.future;
  return (server: server, client: client, conn: conn);
}

void main() {
  group('ServerWebSocketConnection abuse limits', () {
    test(
      'closes socket with 1009 when inbound frame exceeds maxMessageBytes',
      () async {
        final (:server, :client, :conn) = await _pair(maxMessageBytes: 64);
        addTearDown(() async {
          await conn.close();
          await client.close();
          await server.close(force: true);
        });

        final received = <Uint8List>[];
        conn.messages.listen(received.add);

        client.add('ok');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(received, [utf8.encode('ok')]);

        client.add('x' * 128);
        await client.done.timeout(const Duration(seconds: 2));
        expect(client.closeCode, 1009);
      },
    );

    test(
      'closes socket with 1008 when message rate exceeds maxMessagesPerSecond',
      () async {
        final (:server, :client, :conn) = await _pair(maxMessagesPerSecond: 3);
        addTearDown(() async {
          await conn.close();
          await client.close();
          await server.close(force: true);
        });

        conn.messages.listen((_) {});

        for (var i = 0; i < 6; i++) {
          if (client.readyState == WebSocket.open) {
            client.add('m$i');
          }
        }
        await client.done.timeout(const Duration(seconds: 2));
        expect(client.closeCode, 1008);
      },
    );
  });
}
