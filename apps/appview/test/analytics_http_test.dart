// The analytics routes on the node, over real HTTP: the operator query is
// behind the operator session, the public play-event collector answers 204
// whatever it received, and the worker hop is authenticated. Everything
// behind the routes is tested in analytics_test.dart and play_event_test.dart;
// this file is the wiring.
import 'dart:convert';
import 'dart:io';

import 'package:devolve_node/devolve_node.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:multiformats/multiformats.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

typedef Json = Map<String, dynamic>;

const _did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
const _rkey = '3kzaaaaaaaaaa';
const _game = 'at://$_did/$catalogCollection/$_rkey';
// A build CID `validRecordCid` accepts: bafyrei + 52 base-32 characters.
const _buildCid = 'bafyreiaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
final _now = DateTime.utc(2026, 12, 3, 12);

/// A listing with the build the shell will report, so `isPublishedBuild`
/// is true for `(_game, _buildCid)`.
Json _listing() => {
  r'$type': catalogCollection,
  'name': 'Alpha',
  'tagline': 'Alpha, in two minutes.',
  'playUrl': 'https://play.example/alpha',
  'updatedAt': '2026-12-03T09:00:00.000Z',
  'build': {
    'uri': 'at://$_did/gg.devolve.game.build/${List.filled(31, 'a').join()}a',
    'cid': _buildCid,
  },
};

String _recordCid(Json value) =>
    CID.createFromBytes(dagCborEncode(value), Multicodec.dagCbor).toString();

String _batch({
  String kind = 'launch',
  String launch = '0123456789abcdef0123456789abcdef',
}) => jsonEncode({
  'v': 1,
  'events': [
    {
      'launch': launch,
      'kind': kind,
      'game': _game,
      'cid': _buildCid,
      if (kind == 'loaded') 'loadMs': 800,
      if (kind == 'failed') 'failure': 'entry_status',
    },
  ],
});

Future<({int status, Json? json, String text, HttpHeaders headers})> _req(
  HttpClient client,
  String method,
  Uri url, {
  String? token,
  String? origin,
  String? body,
  String contentType = 'application/json',
  Map<String, String>? headers,
}) async {
  final req = await client.openUrl(method, url);
  if (token != null) {
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
  }
  if (origin != null) req.headers.set('Origin', origin);
  if (headers != null) {
    for (final entry in headers.entries) {
      req.headers.set(entry.key, entry.value);
    }
  }
  if (body != null) {
    req.headers.set(HttpHeaders.contentTypeHeader, contentType);
    req.write(body);
  }
  final res = await req.close();
  final text = await utf8.decoder.bind(res).join();
  Json? json;
  if (text.isNotEmpty) {
    try {
      json = jsonDecode(text) as Json;
    } on FormatException {
      // Leave null; the caller can assert on status and text.
    }
  }
  return (status: res.statusCode, json: json, text: text, headers: res.headers);
}

void main() {
  late Database db;
  late AnalyticsStore store;
  late GameDirectory directory;
  late CatalogRollup rollup;
  late SessionListener listener;
  late OperatorSessions operators;
  late String token;
  late HttpClient client;
  late Uri base;
  late IpThrottle playThrottle;
  late DateTime now;

  setUp(() async {
    now = _now;
    db = sqlite3.openInMemory();
    store = AnalyticsStore.inMemory(now: () => _now);
    directory = GameDirectory(db, source: 'http://pds.test', now: () => _now);
    rollup = CatalogRollup(directory: directory, store: store, now: () => now);
    operators = OperatorSessions(['did:plc:admin']);
    token = operators.issue('did:plc:admin')!['session'] as String;
    playThrottle = IpThrottle(maxPerWindow: 3);
    // One collector behind both hops, as in devolve_node.dart.
    final ingest = PlayEventIngest(
      store: store,
      isPublishedBuild: directory.isPublishedBuild,
      now: () => _now,
    );
    final policyStore = AppViewStore.open(':memory:');
    listener = SessionListener(
      store: policyStore,
      throttle: IpThrottle(maxPerWindow: 1000),
      analytics: rollup,
      hub: HubApi(
        directory: directory,
        allowedOrigins: ['https://example.com'],
        playingNowByGame: () => store.runtimePlayingNowByGame(now),
        authorityDid: (game) async => game.uri == _game ? _did : null,
      ),
      playIngest: ingest,
      operatorSessions: operators,
      // The publisher view reads the publisher from the session; the test
      // signs in by naming a DID as the bearer token.
      authenticatePublisher: (request) async {
        final auth = request.headers.value(HttpHeaders.authorizationHeader);
        if (auth == null || !auth.startsWith('Bearer ')) return null;
        final did = auth.substring(7).trim();
        return did == _did || did == 'did:plc:otherpublisher' ? did : null;
      },
      workerInternal: WorkerInternalApi(
        store: policyStore,
        workerTokens: {'worker-1': 't' * 32, 'worker-2': 'u' * 32},
        runtimeSamples: RuntimeSampleIngest(store: store, now: () => now),
        playEvents: ingest,
      ),
      playEventThrottle: playThrottle,
      playEventsProxySecret: 'test-proxy-secret-value',
    );
    await listener.start(port: 0, address: '127.0.0.1');
    client = HttpClient();
    base = Uri.parse('http://127.0.0.1:${listener.port}');
  });

  tearDown(() async {
    client.close(force: true);
    await listener.close();
    store.close();
    db.dispose();
  });

  /// Publishes the game through the directory so its build is current.
  Future<void> publish() => directory.onCommit(
    FirehoseCommit(
      seq: 1,
      repo: _did,
      time: _now,
      ops: [
        FirehoseOp(
          action: 'create',
          path: '$catalogCollection/$_rkey',
          cid: _recordCid(_listing()),
          record: _listing(),
        ),
      ],
    ),
  );

  test(
    'directory counts only connected players from fresh runtime samples',
    () async {
      await publish();
      const world = '0123456789abcdef0123456789abcdef';
      Future<int> report(String key, int seq, int count) async {
        final res = await _req(
          client,
          'POST',
          base.resolve('/internal/worker/runtime-samples'),
          token: key * 32,
          body: jsonEncode({
            'v': 1,
            'samples': [
              {
                'boot': world,
                'seq': seq,
                'at': now.toIso8601String(),
                'day': analyticsDay(now),
                'connected': count,
                'reserved': 1,
                'capacity': 8,
                'accounts': [],
                'seen': [],
                'used': [],
                'worlds': [
                  {
                    'id': world,
                    'game': _game,
                    'connected': count,
                    'reserved': 1,
                    'capacity': 8,
                  },
                ],
              },
            ],
          }),
        );
        return res.status;
      }

      Future<Json> game() async {
        final res = await _req(
          client,
          'GET',
          base.resolve('/v1/games/$_did/$_rkey'),
          origin: 'null',
        );
        expect(res.status, 200);
        expect(res.headers.value('Access-Control-Allow-Origin'), '*');
        return res.json!['game'] as Json;
      }

      expect(await report('x', 1, 7), 401);
      expect((await game())['playingNow'], 0);
      expect(await report('t', 1, 2), 200);
      expect(await report('u', 1, 3), 200);
      final list = await _req(client, 'GET', base.resolve('/v1/games'));
      expect((list.json!['items'] as List).single['playingNow'], 5);
      expect((await game())['playingNow'], 5);
      expect((await game())['authorityDid'], _did);

      now = now.add(const Duration(seconds: 15));
      expect(await report('t', 2, 0), 200);
      expect((await game())['playingNow'], 3);

      now = now.add(const Duration(seconds: 31));
      expect((await game())['playingNow'], 0);
    },
  );

  group('GET /operator/analytics', () {
    test('requires an operator session', () async {
      final anon = await _req(
        client,
        'GET',
        base.resolve('/operator/analytics?metric=published_games'),
      );
      // `_plainError` nests the code under `error`.
      expect(anon.status, 401);
      expect(anon.json?['error'], {
        'code': 'unauthorized',
        'message': 'operator login required',
      });

      final bad = await _req(
        client,
        'GET',
        base.resolve('/operator/analytics?metric=published_games'),
        token: 'not-a-session',
      );
      expect(bad.status, 401);
    });

    test('rejects an unknown metric and a malformed range', () async {
      final metric = await _req(
        client,
        'GET',
        base.resolve('/operator/analytics?metric=nope'),
        token: token,
      );
      expect(metric.status, 400);
      expect((metric.json?['error'] as Json)['code'], 'invalid_request');
      expect(
        (metric.json?['error'] as Json)['message'],
        startsWith('metric must be one of'),
      );

      final range = await _req(
        client,
        'GET',
        base.resolve('/operator/analytics?metric=published_games&from=2026-12-04&to=2026-12-03'),
        token: token,
      );
      expect(range.status, 400);
    });

    test('per-game metrics require game=, and game= is refused on catalog metrics', () async {
      final missing = await _req(
        client,
        'GET',
        base.resolve('/operator/analytics?metric=plays&from=2026-12-01&to=2026-12-04'),
        token: token,
      );
      expect(missing.status, 400);
      expect(
        (missing.json?['error'] as Json)['message'],
        contains('game must be'),
      );

      final wrongScope = await _req(
        client,
        'GET',
        base.resolve('/operator/analytics?metric=published_games&from=2026-12-01&to=2026-12-04&game=$_game'),
        token: token,
      );
      expect(wrongScope.status, 400);
      expect(
        (wrongScope.json?['error'] as Json)['message'],
        contains('not a valid scope'),
      );
    });

    test('a day with no data is unavailable, never zero; the response is no-store', () async {
      await publish();
      await rollup.tick();
      final res = await _req(
        client,
        'GET',
        base.resolve('/operator/analytics?metric=plays&from=2026-12-02&to=2026-12-04&game=$_game'),
        token: token,
      );
      expect(res.status, 200);
      expect(res.headers.value(HttpHeaders.cacheControlHeader), 'no-store');
      final body = res.json!;
      expect(body['scope'], 'game');
      expect(body['game'], _game);
      final points = body['points'] as List;
      expect(points, hasLength(2));
      // No play summary was written for either day: both are unavailable.
      expect(points[0]['coverage'], 'unavailable');
      expect(points[0]['value'], isNull);
      expect(points[1]['coverage'], 'unavailable');
      expect(points[1]['value'], isNull);
    });

    test('counts a play that arrived through the public route', () async {
      await publish();
      final launch = _batch(kind: 'launch');
      final loaded = _batch(kind: 'loaded');
      final play = _batch(kind: 'play');
      for (final body in [launch, loaded, play]) {
        final res = await _req(
          client,
          'POST',
          base.resolve('/v1/play-events'),
          body: body,
        );
        expect(res.status, 204);
      }
      await rollup.tick();
      final res = await _req(
        client,
        'GET',
        base.resolve('/operator/analytics?metric=plays&from=2026-12-03&to=2026-12-04&game=$_game'),
        token: token,
      );
      final points = res.json!['points'] as List;
      expect(points.single['value'], 1);
      expect(points.single['coverage'], 'partial');
    });
  });

  group('POST /v1/play-events', () {
    test('204 for a valid batch, and the events are stored', () async {
      await publish();
      final res = await _req(
        client,
        'POST',
        base.resolve('/v1/play-events'),
        body: _batch(),
      );
      expect(res.status, 204);
      expect(res.text, isEmpty);
      expect(res.headers.value(HttpHeaders.cacheControlHeader), 'no-store');
      final events = store.playEventsForDay('2026-12-03');
      expect(events.map((e) => e.kind), [PlayEventKind.launch]);
    });

    test('204 whatever the body held: garbage, empty, wrong version, unpublished build', () async {
      await publish();
      final bodies = <String>[
        'not json',
        '',
        jsonEncode({'v': 2, 'events': []}),
        jsonEncode({
          'v': 1,
          'events': [
            {
              'launch': '0123456789abcdef0123456789abcdef',
              'kind': 'launch',
              'game': _game,
              'cid': 'bafyreibbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
            },
          ],
        }),
        // A game URI that is not published at all.
        jsonEncode({
          'v': 1,
          'events': [
            {
              'launch': '0123456789abcdef0123456789abcdef',
              'kind': 'launch',
              'game': 'at://$_did/$catalogCollection/3kzzzzzzzzzzz',
              'cid': _buildCid,
            },
          ],
        }),
      ];
      for (final body in bodies) {
        final res = await _req(
          client,
          'POST',
          base.resolve('/v1/play-events'),
          body: body,
        );
        expect(res.status, 204, reason: 'body: $body');
        expect(res.text, isEmpty, reason: 'body: $body');
      }
      expect(store.playEventsForDay('2026-12-03'), isEmpty);
    });

    test('the same batch twice stores once', () async {
      await publish();
      final body = _batch();
      for (var i = 0; i < 2; i++) {
        final res = await _req(
          client,
          'POST',
          base.resolve('/v1/play-events'),
          body: body,
        );
        expect(res.status, 204);
      }
      expect(store.playEventsForDay('2026-12-03'), hasLength(1));
    });

    test('405 on GET, with no CORS preflight blocked', () async {
      final get = await _req(client, 'GET', base.resolve('/v1/play-events'));
      expect(get.status, 405);
      expect((get.json?['error'] as Json)['code'], 'method_not_allowed');

      final preflight = await _req(
        client,
        'OPTIONS',
        base.resolve('/v1/play-events'),
      );
      expect(preflight.status, 204);
      expect(
        preflight.headers.value(HttpHeaders.accessControlAllowMethodsHeader),
        'POST',
      );
    });

    test('a throttled IP still gets 204, and nothing of its batch is stored', () async {
      await publish();
      // The listener allows three per window; this is the fourth.
      String hex(int n) => n.toRadixString(16).padLeft(32, '0');
      for (var i = 0; i < 3; i++) {
        await _req(
          client,
          'POST',
          base.resolve('/v1/play-events'),
          body: _batch(launch: hex(i)),
        );
      }
      final throttled = await _req(
        client,
        'POST',
        base.resolve('/v1/play-events'),
        body: _batch(launch: hex(99)),
      );
      expect(throttled.status, 204);
      expect(throttled.text, isEmpty);
      final launches = store
          .playEventsForDay('2026-12-03')
          .where((e) => e.kind == PlayEventKind.launch)
          .map((e) => e.launch);
      expect(launches, isNot(contains(hex(99))));
      expect(launches, hasLength(3));
    });

    test('proxied play events use separate HMAC client-key buckets', () async {
      await publish();
      String hex(int n) => n.toRadixString(16).padLeft(32, '0');
      // Exhaust client key A (3/window).
      for (var i = 0; i < 3; i++) {
        await _req(
          client,
          'POST',
          base.resolve('/v1/play-events'),
          body: _batch(launch: hex(i)),
          headers: {
            'X-Devolve-Play-Proxy': 'test-proxy-secret-value',
            'X-Devolve-Client-Key': 'a' * 32,
          },
        );
      }
      // Fourth event for key A is throttled; key B still succeeds.
      await _req(
        client,
        'POST',
        base.resolve('/v1/play-events'),
        body: _batch(launch: hex(10)),
        headers: {
          'X-Devolve-Play-Proxy': 'test-proxy-secret-value',
          'X-Devolve-Client-Key': 'a' * 32,
        },
      );
      await _req(
        client,
        'POST',
        base.resolve('/v1/play-events'),
        body: _batch(launch: hex(11)),
        headers: {
          'X-Devolve-Play-Proxy': 'test-proxy-secret-value',
          'X-Devolve-Client-Key': 'b' * 32,
        },
      );
      // Wrong secret shares the direct IP bucket, separate from key B.
      final launches = store
          .playEventsForDay('2026-12-03')
          .where((e) => e.kind == PlayEventKind.launch)
          .map((e) => e.launch)
          .toList();
      expect(launches, isNot(contains(hex(10))));
      expect(launches, contains(hex(11)));
      expect(launches, hasLength(4));
    });

    test('503 when the collector is not configured', () async {
      final bare = SessionListener(
        store: AppViewStore.open(':memory:'),
        throttle: IpThrottle(maxPerWindow: 1000),
      );
      await bare.start(port: 0, address: '127.0.0.1');
      addTearDown(bare.close);
      final res = await _req(
        client,
        'POST',
        Uri.parse('http://127.0.0.1:${bare.port}/v1/play-events'),
        body: _batch(),
      );
      expect(res.status, 503);
      expect((res.json?['error'] as Json)['code'], 'unavailable');
    });
  });

  group('POST /internal/worker/play-events', () {
    test('401 without a worker token; 204 with one, and the events are stored', () async {
      await publish();
      final url = base.resolve('/internal/worker/play-events');
      final anon = await _req(client, 'POST', url, body: _batch());
      expect(anon.status, 401);

      final wrong = await _req(
        client,
        'POST',
        url,
        token: 'not-a-worker-token',
        body: _batch(),
      );
      expect(wrong.status, 401);
      expect(store.playEventsForDay('2026-12-03'), isEmpty);

      final ok = await _req(
        client,
        'POST',
        url,
        token: 't' * 32,
        body: _batch(),
      );
      expect(ok.status, 204);
      expect(ok.text, isEmpty);
      expect(store.playEventsForDay('2026-12-03'), hasLength(1));
    });

    test('405 on GET', () async {
      final res = await _req(
        client,
        'GET',
        base.resolve('/internal/worker/play-events'),
        token: 't' * 32,
      );
      expect(res.status, 405);
    });
  });

  group('GET /v1/publisher/analytics', () {
    /// Signs in as [_did], the publisher of [_game].
    String publisherToken() => _did;

    test('401 without a publisher sign-in', () async {
      final url = base.resolve(
        '/v1/publisher/analytics?metric=launches&from=2026-12-01'
        '&to=2026-12-02&game=$_game',
      );
      final anon = await _req(client, 'GET', url);
      expect(anon.status, 401);
      expect((anon.json?['error'] as Json)['code'], 'unauthorized');

      final bad = await _req(client, 'GET', url, token: 'not-a-publisher');
      expect(bad.status, 401);
    });

    test('200 for the publisher\'s own game, suppression applied', () async {
      await publish();
      await _req(
        client,
        'POST',
        base.resolve('/v1/play-events'),
        body: _batch(),
      );
      await rollup.tick();
      final url = base.resolve(
        '/v1/publisher/analytics?metric=launches&from=2026-12-03'
        '&to=2026-12-04&game=$_game',
      );
      final openDay = await _req(client, 'GET', url, token: publisherToken());
      expect(openDay.status, 200);
      expect(openDay.json!['points'], isEmpty);
      now = DateTime.utc(2026, 12, 4);
      await rollup.tick();
      final res = await _req(client, 'GET', url, token: publisherToken());
      expect(res.status, 200);
      expect(res.headers.value('cache-control'), contains('no-store'));
      final json = res.json!;
      expect(json['scope'], 'game');
      expect(json['game'], _game);
      expect(json['source'], 'browser');
      // One launch is below the minimum of five, so the day is withheld.
      final point = (json['points'] as List).single as Json;
      expect(point['value'], isNull);
      expect(point['coverage'], 'suppressed');
    });

    test('403 for another publisher\'s game', () async {
      final url = base.resolve(
        '/v1/publisher/analytics?metric=launches&from=2026-12-01'
        '&to=2026-12-02'
        '&game=at://did:plc:otherpublisher/$catalogCollection/$_rkey',
      );
      final res = await _req(
        client,
        'GET',
        url,
        token: publisherToken(),
      );
      expect(res.status, 403);
    });

    test('400 for a catalog metric and for a missing game', () async {
      final catalog = await _req(
        client,
        'GET',
        base.resolve(
          '/v1/publisher/analytics?metric=published_games'
          '&from=2026-12-01&to=2026-12-02',
        ),
        token: publisherToken(),
      );
      expect(catalog.status, 400);

      final noGame = await _req(
        client,
        'GET',
        base.resolve(
          '/v1/publisher/analytics?metric=launches'
          '&from=2026-12-01&to=2026-12-02',
        ),
        token: publisherToken(),
      );
      expect(noGame.status, 400);
    });
  });

  group('GET /v1/moderation', () {
    test('announces browser reporting; the gateway reads it per render', () async {
      final on = await _req(
        client,
        'GET',
        base.resolve('/v1/moderation?did=$_did'),
      );
      expect(on.status, 200);
      expect(on.json, {'blocked': false, 'browserReporting': true});

      // The listener carries the operator's setting. Turning browser
      // reporting off changes only that field: the game is still served,
      // and analytics is still on.
      final offStore = AppViewStore.open(':memory:');
      addTearDown(offStore.close);
      final off = SessionListener(
        store: offStore,
        throttle: IpThrottle(maxPerWindow: 1000),
        browserReporting: false,
      );
      await off.start(port: 0, address: '127.0.0.1');
      addTearDown(off.close);
      final offClient = HttpClient();
      addTearDown(() => offClient.close(force: true));
      final res = await _req(
        offClient,
        'GET',
        Uri.parse('http://127.0.0.1:${off.port}/v1/moderation?did=$_did'),
      );
      expect(res.status, 200);
      expect(res.json, {'blocked': false, 'browserReporting': false});
      expect(res.headers.value('cache-control'), contains('no-store'));
    });
  });

  group('hub.analytics.runtimeNodes', () {
    /// A sample batch from [world] for the test's game.
    String body(String world, int seq, int connected) => jsonEncode({
      'v': 1,
      'samples': [
        {
          'boot': world,
          'seq': seq,
          'at': now.toIso8601String(),
          'day': analyticsDay(now),
          'connected': connected,
          'reserved': 0,
          'capacity': 8,
          'accounts': [],
          'seen': [],
          'used': [],
          'worlds': [
            {
              'id': world,
              'game': _game,
              'connected': connected,
              'reserved': 0,
              'capacity': 8,
            },
          ],
        },
      ],
    });

    test('an authenticated worker not on the list is refused and gets no day key',
        () async {
      const world = '0123456789abcdef0123456789abcdef';
      final policy = AppViewStore.open(':memory:');
      addTearDown(policy.close);
      final samples = RuntimeSampleIngest(store: store, now: () => now);
      final api = WorkerInternalApi(
        store: policy,
        workerTokens: {
          'runtime': 'r' * 32,
          'authority': 'a' * 32,
        },
        runtimeNodes: ['runtime'],
        runtimeSamples: samples,
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen(api.handle);
      final direct = HttpClient();
      addTearDown(() => direct.close(force: true));
      final origin = Uri.parse('http://127.0.0.1:${server.port}');

      // The authority holds a worker token but is not a runtime: it cannot
      // post samples, and its moderation snapshot carries no day secret.
      final refused = await _req(
        direct,
        'POST',
        origin.resolve('/internal/worker/runtime-samples'),
        token: 'a' * 32,
        body: body(world, 1, 3),
      );
      expect(refused.status, 403);
      expect(refused.json, {'error': 'not_a_runtime'});

      final policySnapshot = await _req(
        direct,
        'GET',
        origin.resolve('/internal/worker/moderation'),
        token: 'a' * 32,
      );
      expect(policySnapshot.status, 200);
      expect(policySnapshot.json!.containsKey('analyticsDayKeys'), isFalse);

      // The runtime is allowed both.
      final ok = await _req(
        direct,
        'POST',
        origin.resolve('/internal/worker/runtime-samples'),
        token: 'r' * 32,
        body: body(world, 1, 3),
      );
      expect(ok.status, 200);
      expect(ok.json!['applied'], 1);

      final runtimeSnapshot = await _req(
        direct,
        'GET',
        origin.resolve('/internal/worker/moderation'),
        token: 'r' * 32,
      );
      expect(runtimeSnapshot.status, 200);
      expect(runtimeSnapshot.json!['analyticsDayKeys'], isA<Map>());
    });

    test('absent list: every worker token is a runtime, as before', () async {
      const world = '0123456789abcdef0123456789abcdef';
      final policy = AppViewStore.open(':memory:');
      addTearDown(policy.close);
      final api = WorkerInternalApi(
        store: policy,
        workerTokens: {'anything': 'x' * 32},
        runtimeSamples: RuntimeSampleIngest(store: store, now: () => now),
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen(api.handle);
      final direct = HttpClient();
      addTearDown(() => direct.close(force: true));
      final origin = Uri.parse('http://127.0.0.1:${server.port}');

      final posted = await _req(
        direct,
        'POST',
        origin.resolve('/internal/worker/runtime-samples'),
        token: 'x' * 32,
        body: body(world, 1, 2),
      );
      expect(posted.status, 200);
      final snapshot = await _req(
        direct,
        'GET',
        origin.resolve('/internal/worker/moderation'),
        token: 'x' * 32,
      );
      expect(snapshot.json!['analyticsDayKeys'], isA<Map>());
    });
  });
}
