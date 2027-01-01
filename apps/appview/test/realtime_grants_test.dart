import 'dart:convert';
import 'dart:io';

import 'package:devolve_node/devolve_node.dart';
import 'package:test/test.dart';

const _pubA = 'did:plc:publisheraaaaaaaaaaaaaaa';
const _pubB = 'did:plc:publisherbbbbbbbbbbbbbbb';
String _game(String pub, int n) =>
    'at://$pub/gg.devolve.game.catalog/3k2a22222222${String.fromCharCode(96 + n)}';

void main() {
  test('PolicyStore realtime_grants enforces 3-game free cap and bumps revision', () {
    final store = AppViewStore.open(':memory:');
    addTearDown(store.close);

    final rev0 = store.moderationRevision();
    expect(store.isRealtimeEnabled(_game(_pubA, 1)), isFalse);

    store.setRealtimeGrant(
      gameUri: _game(_pubA, 1),
      publisherDid: _pubA,
      enabled: true,
    );
    store.setRealtimeGrant(
      gameUri: _game(_pubA, 2),
      publisherDid: _pubA,
      enabled: true,
    );
    store.setRealtimeGrant(
      gameUri: _game(_pubA, 3),
      publisherDid: _pubA,
      enabled: true,
    );

    expect(store.moderationRevision(), greaterThan(rev0));
    expect(store.isRealtimeEnabled(_game(_pubA, 1)), isTrue);
    expect(store.listRealtimeGrants(publisherDid: _pubA, enabledOnly: true), hasLength(3));

    // 4th free game for the same publisher is rejected.
    expect(
      () => store.setRealtimeGrant(
        gameUri: _game(_pubA, 4),
        publisherDid: _pubA,
        enabled: true,
      ),
      throwsA(isA<RealtimeGrantLimitException>()),
    );

    // Re-enabling an already-enabled game is idempotent.
    store.setRealtimeGrant(
      gameUri: _game(_pubA, 2),
      publisherDid: _pubA,
      enabled: true,
    );

    // Disabling one frees a slot for the 4th game.
    store.setRealtimeGrant(
      gameUri: _game(_pubA, 1),
      publisherDid: _pubA,
      enabled: false,
    );
    expect(store.isRealtimeEnabled(_game(_pubA, 1)), isFalse);
    store.setRealtimeGrant(
      gameUri: _game(_pubA, 4),
      publisherDid: _pubA,
      enabled: true,
    );
    expect(store.isRealtimeEnabled(_game(_pubA, 4)), isTrue);

    // Another publisher has an independent 3-game quota.
    store.setRealtimeGrant(
      gameUri: _game(_pubB, 1),
      publisherDid: _pubB,
      enabled: true,
    );
    expect(store.listRealtimeGrants(enabledOnly: true), hasLength(4));
  });

  test('/v1/publisher/realtime and /internal/worker/moderation propagate opt-in grants', () async {
    final store = AppViewStore.open(':memory:');
    addTearDown(store.close);
    final workerApi = WorkerInternalApi(
      store: store,
      workerTokens: const {'w1': 'internal-worker-secret-token'},
    );
    final listener = SessionListener(
      store: store,
      throttle: IpThrottle(maxPerWindow: 1000),
      workerInternal: workerApi,
      authenticatePublisher: (req) {
        final auth = req.headers.value(HttpHeaders.authorizationHeader);
        if (auth == 'Bearer pub-a') return _pubA;
        if (auth == 'Bearer pub-b') return _pubB;
        return null;
      },
    );
    await listener.start(port: 0, address: '127.0.0.1');
    addTearDown(listener.close);

    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    Future<({int status, Map<String, dynamic> body})> reqJson(
      String method,
      String path, {
      String? token,
      Map<String, dynamic>? body,
    }) async {
      final req = await client.openUrl(
        method,
        Uri.parse('http://127.0.0.1:${listener.port}$path'),
      );
      if (token != null) {
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
      }
      final res = await req.close();
      final text = await utf8.decodeStream(res);
      return (
        status: res.statusCode,
        body: text.isEmpty
            ? const <String, dynamic>{}
            : jsonDecode(text) as Map<String, dynamic>,
      );
    }

    // Unauthenticated request rejected with 401.
    final unauth = await reqJson('GET', '/v1/publisher/realtime');
    expect(unauth.status, 401);

    // Publisher A cannot toggle Publisher B's game -> 403.
    final wrongOwner = await reqJson(
      'POST',
      '/v1/publisher/realtime',
      token: 'pub-a',
      body: {'gameUri': _game(_pubB, 1), 'enabled': true},
    );
    expect(wrongOwner.status, 403);

    // Publisher A enables 3 games, 4th returns 429 free_tier_limit_reached.
    for (var i = 1; i <= 3; i++) {
      final res = await reqJson(
        'POST',
        '/v1/publisher/realtime',
        token: 'pub-a',
        body: {'gameUri': _game(_pubA, i), 'enabled': true},
      );
      expect(res.status, 200);
      expect((res.body['grant'] as Map)['enabled'], isTrue);
    }
    final fourth = await reqJson(
      'POST',
      '/v1/publisher/realtime',
      token: 'pub-a',
      body: {'gameUri': _game(_pubA, 4), 'enabled': true},
    );
    expect(fourth.status, 429);
    expect((fourth.body['error'] as Map)['code'], 'free_tier_limit_reached');

    // GET lists Publisher A's 3 grants.
    final listRes = await reqJson(
      'GET',
      '/v1/publisher/realtime',
      token: 'pub-a',
    );
    expect(listRes.status, 200);
    expect(listRes.body['maxFreeGames'], 3);
    expect(listRes.body['grants'], hasLength(3));

    // /internal/worker/moderation includes all 3 realtimeEnabledGames.
    final modRes = await reqJson(
      'GET',
      '/internal/worker/moderation',
      token: 'internal-worker-secret-token',
    );
    expect(modRes.status, 200);
    expect(
      modRes.body['realtimeEnabledGames'],
      unorderedEquals([_game(_pubA, 1), _game(_pubA, 2), _game(_pubA, 3)]),
    );
  });
}
