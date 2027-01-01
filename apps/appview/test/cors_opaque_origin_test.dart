import 'dart:io';

import 'package:test/test.dart';

import 'package:devolve_node/src/listener_gates.dart';

void main() {
  group('opaque Origin: null CORS scoping', () {
    late HttpServer server;
    late OriginGate gate;

    setUp(() async {
      gate = OriginGate(const ['https://devolve.gg', 'null']);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        applyCorsHeaders(request, gate);
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    Future<HttpClientResponse> send(String path, String origin) async {
      final client = HttpClient();
      try {
        final req = await client.open(
          'OPTIONS',
          server.address.host,
          server.port,
          path,
        );
        req.headers.set('Origin', origin);
        final res = await req.close();
        await res.drain<void>();
        return res;
      } finally {
        client.close();
      }
    }

    test('allows Origin: null on game-facing endpoints without credentials', () async {
      for (final path in const [
        '/ident/device-account',
        '/ident/recover',
        '/v1/games',
        '/v1/games/resolve',
        '/v1/activity',
        '/v1/moderation',
        '/v1/play-events',
        '/auth/player/service-exchange',
        '/auth/player/repo/com.atproto.repo.putRecord',
      ]) {
        final res = await send(path, 'null');
        expect(
          res.headers.value('Access-Control-Allow-Origin'),
          'null',
          reason: 'Expected Origin: null allowed on $path',
        );
        expect(res.headers.value('Vary'), 'Origin');
        expect(res.headers.value('Access-Control-Allow-Credentials'), isNull);
      }
    });

    test('blocks Origin: null on privileged publisher, operator, and auth routes', () async {
      for (final path in const [
        '/v1/publisher/analytics',
        '/v1/publisher/realtime',
        '/operator/moderation',
        '/operator/analytics',
        '/operator/session',
        '/auth/start',
        '/auth/operator/start',
        '/auth/publisher-secret/start',
        '/auth/result',
        '/internal/worker/moderation',
      ]) {
        final res = await send(path, 'null');
        expect(
          res.headers.value('Access-Control-Allow-Origin'),
          isNull,
          reason: 'Origin: null must not be allowed on $path',
        );
        expect(res.headers.value('Access-Control-Allow-Credentials'), isNull);
      }
    });

    test('still allows explicit https origins on privileged routes', () async {
      final res = await send('/v1/publisher/analytics', 'https://devolve.gg');
      expect(
        res.headers.value('Access-Control-Allow-Origin'),
        'https://devolve.gg',
      );
      expect(res.headers.value('Access-Control-Allow-Credentials'), isNull);
    });
  });
}
