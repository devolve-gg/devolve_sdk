import 'dart:async';
import 'dart:io';

import 'package:devolve_realtime/client.dart';
import 'package:test/test.dart';

void main() {
  test(
    'exact origin includes scheme and port, with TLS except on loopback',
    () {
      final policy = RealtimeEndpointPolicy([
        'https://PLAY.example:443',
        'http://[::1]:8080',
      ]);
      policy.requireTrusted(Uri.parse('wss://play.example/play/a'));
      policy.requireTrusted(Uri.parse('ws://[::1]:8080/play/a'));
      for (final url in [
        'ws://play.example',
        'wss://play.example:444',
        'wss://sub.play.example',
        'wss://user@play.example',
        'ws://[::1]:8081',
      ]) {
        expect(
          () => policy.requireTrusted(Uri.parse(url)),
          throwsArgumentError,
        );
      }
      expect(
        () => RealtimeEndpointPolicy(['https://play.example/path']),
        throwsArgumentError,
      );
    },
  );

  test(
    'credentials and refresh callbacks require a configured destination',
    () async {
      for (final query in [
        '',
        '?invite=private',
        '?session=resume',
        '?ticket=short',
      ]) {
        var calls = 0;
        final client = WorldClient(
          uri: Uri.parse('wss://unexpected.example/play/a$query'),
          ticketRefresher: query.isEmpty
              ? () async {
                  calls++;
                  throw StateError('mint');
                }
              : null,
          transportConnector: (_) async {
            calls++;
            throw StateError('dial');
          },
        );
        addTearDown(client.close);
        await expectLater(client.connect(), throwsArgumentError);
        expect(calls, 0);
      }
      var dials = 0;
      final channel = AgentChannel(
        serverName: 'test',
        tools: [],
        allowedRelayOrigins: ['https://game.example'],
        connectSocket: (_, {protocols}) async {
          dials++;
          throw StateError('dial');
        },
      );
      expect(
        () => channel.start(Uri.parse('https://other.example')),
        throwsArgumentError,
      );
      expect(channel.active, isFalse);
      expect(dials, 0);
    },
  );

  test(
    'a refreshed URL cannot move a resume secret to another trusted world',
    () async {
      final pair = MemoryTransportPair();
      final refreshed = Completer<void>();
      var dials = 0;
      final client = WorldClient(
        uri: Uri.parse('wss://first.example/play/a?ticket=one'),
        allowedRealtimeOrigins: [
          'https://first.example',
          'https://second.example',
        ],
        ticketRefresher: () async {
          if (!refreshed.isCompleted) refreshed.complete();
          return Uri.parse('wss://second.example/play/a?ticket=two');
        },
        transportConnector: (_) async {
          dials++;
          return pair.a;
        },
      );
      addTearDown(client.close);
      await client.connect();
      client.dropConnection();
      await refreshed.future.timeout(const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);
      expect(dials, 1);
    },
  );

  test(
    'native handshake rejects redirects without contacting their destination',
    () async {
      final second = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final first = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => second.close(force: true));
      addTearDown(() => first.close(force: true));
      var received = 0;
      second.listen((r) {
        received++;
        r.response.close();
      });
      first.listen(
        (r) => r.response.redirect(
          Uri.parse('http://127.0.0.1:${second.port}/forward'),
        ),
      );
      final client = WorldClient(
        uri: Uri.parse('ws://127.0.0.1:${first.port}/play/a?ticket=one'),
        allowedRealtimeOrigins: ['http://127.0.0.1:${first.port}'],
      );
      addTearDown(client.close);
      await expectLater(client.connect(), throwsA(isA<WebSocketException>()));
      expect(received, 0);
    },
  );

  test('an advertised endpoint must come from the expected publisher repo', () {
    const did = 'did:plc:studio';
    const game = 'at://$did/gg.devolve.game.catalog/chess';
    WorldInvite invite(String author) => WorldInvite.fromPublisherRecord(
      WorldRecord.fromJson(WorldId(author, 'world'), {
        'game': game,
        'endpoint': 'wss://play.example/play/chess',
      }),
      publisherDid: did,
      gameUri: game,
    );
    expect(invite(did).worldKey, 'chess');
    expect(() => invite('did:plc:player'), throwsArgumentError);
  });
}
