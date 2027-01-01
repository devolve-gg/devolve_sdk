import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_realtime/devolve_realtime.dart';
import 'package:test/test.dart';

void main() {
  test(
    'upgradeBoundedWebSocket rejects 100 MB declared frame header immediately without allocating',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final serverSawErrorOrDone = Completer<void>();
      server.listen((request) async {
        final ws = await upgradeBoundedWebSocket(
          request,
          maxMessageBytes: 1024,
        );
        ws.listen(
          (_) {},
          onError: (_) {
            if (!serverSawErrorOrDone.isCompleted) {
              serverSawErrorOrDone.complete();
            }
          },
          onDone: () {
            if (!serverSawErrorOrDone.isCompleted) {
              serverSawErrorOrDone.complete();
            }
          },
        );
      });

      final raw = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
      addTearDown(raw.destroy);

      // Perform manual WebSocket HTTP handshake requesting permessage-deflate.
      raw.write(
        'GET / HTTP/1.1\r\n'
        'Host: 127.0.0.1:${server.port}\r\n'
        'Upgrade: websocket\r\n'
        'Connection: Upgrade\r\n'
        'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n'
        'Sec-WebSocket-Version: 13\r\n'
        'Sec-WebSocket-Extensions: permessage-deflate\r\n'
        '\r\n',
      );
      await raw.flush();

      final responseBuf = BytesBuilder();
      final handshakeDone = Completer<String>();
      final clientClosed = Completer<void>();
      raw.listen(
        (chunk) {
          if (!handshakeDone.isCompleted) {
            responseBuf.add(chunk);
            final text = utf8.decode(responseBuf.toBytes(), allowMalformed: true);
            if (text.contains('\r\n\r\n')) {
              handshakeDone.complete(text);
            }
          }
        },
        onDone: () {
          if (!clientClosed.isCompleted) clientClosed.complete();
        },
        onError: (_) {
          if (!clientClosed.isCompleted) clientClosed.complete();
        },
      );

      final handshake = await handshakeDone.future.timeout(
        const Duration(seconds: 5),
      );
      expect(handshake, contains('101 Switching Protocols'));
      expect(handshake.toLowerCase(), isNot(contains('sec-websocket-extensions')));

      // Send ONLY a 14-byte RFC 6455 masked header declaring a 100 MB payload
      // (no payload bytes allocated or sent!).
      const hundredMb = 100 * 1024 * 1024;
      final header = Uint8List(14);
      header[0] = 0x82; // FIN + binary opcode
      header[1] = 0x80 | 127; // MASK + 64-bit extended length
      // Bytes 2..9: 64-bit big-endian length = 100 MB
      header[6] = (hundredMb >> 24) & 0xff;
      header[7] = (hundredMb >> 16) & 0xff;
      header[8] = (hundredMb >> 8) & 0xff;
      header[9] = hundredMb & 0xff;
      // Bytes 10..13: mask key (zeros)
      raw.add(header);
      await raw.flush();

      await serverSawErrorOrDone.future.timeout(const Duration(seconds: 5));
      await clientClosed.future.timeout(const Duration(seconds: 5));
    },
  );

  test('upgradeBoundedWebSocket delivers normal messages within limit', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((request) async {
      final ws = await upgradeBoundedWebSocket(
        request,
        maxMessageBytes: 1024,
      );
      ws.listen((data) {
        ws.add('echo:$data');
      });
    });

    final client = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/',
      compression: CompressionOptions.compressionOff,
    );
    addTearDown(client.close);

    final reply = Completer<String>();
    client.listen((msg) {
      if (!reply.isCompleted) reply.complete(msg as String);
    });
    client.add('hello');
    expect(await reply.future.timeout(const Duration(seconds: 5)), 'echo:hello');
  });
}
