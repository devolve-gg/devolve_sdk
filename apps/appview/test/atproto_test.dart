import 'dart:async';
import 'dart:convert';

import 'package:atproto_oauth_client/atproto_oauth_client.dart';
import 'package:devolve_node/devolve_node.dart';
import 'package:devolve_node/src/ident/player_oauth_games.dart';
import 'package:devolve_publishing/devolve_publishing.dart'
    show buildCollection, catalogCollection, manifestKey, hashSecret;
import 'package:devolve_atproto/devolve_atproto.dart' show fileCid;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'atproto_world.dart';

/// AppView test node wired with [AtprotoAuthProvider] pointed at [FakeAtprotoWorld].
class AtprotoNode {
  AtprotoNode._(this.listener, this.store, this.provider);

  final SessionListener listener;
  final AppViewStore store;
  final AtprotoAuthProvider provider;

  late final Uri base = Uri.parse('http://127.0.0.1:${listener.port}');

  static Future<AtprotoNode> start(
    FakeAtprotoWorld world, {
    List<String> allowedOrigins = const [],
    List<String> adminDids = const [],
    Uri? operatorWebOrigin,
    bool repoWriteScope = false,
    Future<Map<String, dynamic>> Function(Map<String, dynamic>)?
    publisherSecret,
    Future<Map<String, dynamic>> Function(Map<String, dynamic>)? operatorHttp,
    String Function(String did, String? handle)? mintSession,
  }) async {
    final store = AppViewStore.open(':memory:');
    final keys = await ClientKeys.generate();
    final resolver = NodeAtprotoResolver(
      entrywayUrl: world.origin,
      plcDirectoryUrl: world.origin,
      httpClient: world.client,
      allowPrivateNetwork: true,
    );
    final provider = AtprotoAuthProvider(
      publicBaseUrl: 'http://127.0.0.1:0',
      keys: keys,
      repoWriteScope: repoWriteScope,
      mintSession: mintSession,
      identityResolver: resolver,
      httpClientFactory: world.newClient,
      allowPrivateNetwork: true,
    );
    final listener = SessionListener(
      store: store,
      throttle: IpThrottle(maxPerWindow: 1000),
      atproto: provider,
      playerOAuthGames: PlayerOAuthGames.fromNetwork(
        store,
        resolver,
        world.client,
      ),
      operatorSessions: OperatorSessions(adminDids),
      operatorWebOrigin: operatorWebOrigin,
      publisherSecret: publisherSecret,
      operatorHttp: operatorHttp,
      allowedOrigins: allowedOrigins,
    );
    await listener.start(port: 0, address: '127.0.0.1');
    provider.publicBaseUrl = 'http://127.0.0.1:${listener.port}';
    return AtprotoNode._(listener, store, provider);
  }

  Future<void> stop() async {
    await listener.close();
    store.close();
  }

  /// Drives `/auth/start` (or `/auth/player/start`) → `/auth/continue` (sets
  /// first-party cookie) → AS authorize → `/auth/callback` (sends cookie) →
  /// `/auth/result` (sends cookie).
  Future<Map<String, dynamic>> signIn(
    FakeAtprotoWorld world,
    String handle, {
    bool playerOnly = false,
  }) async {
    final startRes = await _get(
      base.replace(
        path: playerOnly ? '/auth/player/start' : '/auth/start',
        queryParameters: {'handle': handle, 'format': 'json'},
      ),
    );
    expect(startRes.statusCode, 200, reason: startRes.body);
    final startBody = jsonDecode(startRes.body) as Map<String, dynamic>;
    final continueUrl = Uri.parse(startBody['authorizationUrl'] as String);
    expect(continueUrl.path, '/auth/continue');

    // Simulate top-level browser redirect chain carrying first-party cookies.
    final cookies = <String, String>{};
    final browser = await _followRedirects(
      world.client,
      continueUrl,
      cookies: cookies,
    );
    expect(browser.statusCode, 200, reason: browser.body);

    for (var i = 0; i < 100; i++) {
      final res = await _get(
        base.replace(
          path: '/auth/result',
          queryParameters: {'flow': startBody['flow'] as String},
        ),
        cookieHeader: _cookieHeader(cookies),
      );
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      if (body['status'] == 'pending') {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        continue;
      }
      expect(body['status'], 'ok', reason: res.body);
      return body;
    }
    fail('sign-in never completed');
  }
}

void main() {
  late FakeAtprotoWorld world;

  setUp(() async {
    world = FakeAtprotoWorld();
    world.addIdentity('alice.test', 'did:plc:alice', displayName: 'Alice');
    world.addIdentity('bob.test', 'did:plc:bob', displayName: 'Bob');
    await world.start();
  });

  tearDown(() => world.stop());

  test(
    'CLI OAuth handoff requires its verifier and consumes the session once',
    () async {
      final node = await AtprotoNode.start(
        world,
        mintSession: (did, _) => 'gs_$did',
      );
      addTearDown(node.stop);
      final verifier = 'a' * 64;
      final start = await http.get(
        node.base
            .resolve('/auth/start')
            .replace(
              queryParameters: {
                'handle': 'alice.test',
                'format': 'json',
                'handoff': hashSecret(verifier),
              },
            ),
      );
      expect(start.statusCode, 200, reason: start.body);
      final flow = jsonDecode(start.body) as Map;
      final result = node.base.resolve('/auth/result?flow=${flow['flow']}');
      Future<http.Response> poll(String secret) =>
          http.get(result, headers: {'authorization': 'Bearer $secret'});
      expect((await poll(verifier)).statusCode, 202);
      final browser = await _followRedirects(
        world.client,
        Uri.parse(flow['authorizationUrl'] as String),
        cookies: {},
      );
      expect(browser.statusCode, 200, reason: browser.body);
      expect(browser.body, isNot(contains('gs_')));
      expect((await poll('b' * 64)).statusCode, 403);
      final completed = await poll(verifier);
      expect(completed.statusCode, 200, reason: completed.body);
      expect(jsonDecode(completed.body)['session'], 'gs_did:plc:alice');
      expect((await poll(verifier)).statusCode, 410);
    },
  );

  test(
    'Publisher OAuth handoff requires its verifier and consumes the session once',
    () async {
      const owner = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
      world.addIdentity('publisher.test',owner,displayName:'Publisher');
      final node = await AtprotoNode.start(
        world,
        mintSession: (did, _) => 'gs_$did',
      );
      addTearDown(node.stop);
      final verifier = 'a' * 64;
      final start = await http.get(
        node.base
            .resolve('/auth/publisher/start')
            .replace(
              queryParameters: {
                'handle': 'publisher.test',
                'format': 'json',
                'handoff': hashSecret(verifier),
              },
            ),
      );
      expect(start.statusCode, 200, reason: start.body);
      final flow = jsonDecode(start.body) as Map;
      final result = node.base.resolve('/auth/result?flow=${flow['flow']}');
      Future<http.Response> poll(String secret) =>
          http.get(result, headers: {'authorization': 'Bearer $secret'});
      expect((await poll(verifier)).statusCode, 202);
      final browser = await _followRedirects(
        world.client,
        Uri.parse(flow['authorizationUrl'] as String),
        cookies: {},
      );
      expect(browser.statusCode, 200, reason: browser.body);
      expect(browser.body, isNot(contains('gs_')));
      expect((await poll('b' * 64)).statusCode, 403);
      final completed = await poll(verifier);
      expect(completed.statusCode, 200, reason: completed.body);
      final issued = jsonDecode(completed.body);
      expect(issued['session'],matches(RegExp(r'^pub_[A-Za-z0-9_-]{43}$')));
      expect(node.store.publisherFor('Bearer ${issued['session']}','storage'),owner);
      expect(world.parForms.values.last['scope'],contains('gg.devolve.auth.createPublisherSession'));
      expect(DateTime.parse(issued['expiresAt']).isAfter(DateTime.now()),isTrue);
      expect((await poll(verifier)).statusCode, 410);
    },
  );

  test(
    'publisher secret redemption is one-use, DID-bound and separate from game and operator sessions',
    () async {
      final calls = <Map<String, dynamic>>[];
      final node = await AtprotoNode.start(
        world,
        publisherSecret: (body) async {
          calls.add(body);
          return {'ok': true};
        },
      );
      addTearDown(node.stop);
      final verifier = 'c' * 64;
      final callback = Uri.parse('http://127.0.0.1:49153/oauth/callback');
      Future<(String, String)> authorize() async {
        final start = await _get(
          node.base
              .resolve('/auth/publisher-secret/start')
              .replace(
                queryParameters: {
                  'handle': 'alice.test',
                  'format': 'json',
                  'port': '49153',
                  'handoff': hashSecret(verifier),
                },
              ),
        );
        final flow = jsonDecode(start.body);
        final redirect = await _followRedirects(
          world.client,
          Uri.parse(flow['authorizationUrl']),
          cookies: {},
          stopBefore: callback,
        );
        return (
          flow['flow'] as String,
          Uri.parse(redirect.headers['location']!).queryParameters['code']!,
        );
      }

      Future<int> submit(
        String flow,
        String proof,
        String code,
        String did,
      ) async => (await http.post(
        node.base.resolve('/publisher/secret?flow=$flow'),
        headers: {
          'authorization': 'Bearer $proof',
          'X-Devolve-Publisher-Code': code,
        },
        body: jsonEncode({
          'publisher': did,
          'game': '3k2a222222222',
          'action': 'list',
        }),
      )).statusCode;
      final (first, binding) = await authorize();
      expect(await submit(first, 'gs_alice', binding, 'did:plc:alice'), 403);
      expect(await submit(first, verifier, 'wrong', 'did:plc:alice'), 403);
      expect(
        (await _get(node.base.resolve('/auth/result?flow=$first'))).statusCode,
        403,
      );
      expect(await submit(first, verifier, binding, 'did:plc:bob'), 403);
      final (second, code) = await authorize();
      expect(await submit(second, verifier, code, 'did:plc:alice'), 200);
      expect(await submit(second, verifier, code, 'did:plc:alice'), 403);
      expect(calls.single['publisher'], 'did:plc:alice');
    },
  );

  test(
    'operator OAuth requires browser and CLI proof and enforces the DID on every route',
    () async {
      final admins = ['did:plc:alice'];
      final node = await AtprotoNode.start(
        world,
        adminDids: admins,
        operatorHttp: (body) async {
          expect(body, {
            'actor': 'did:plc:alice',
            'target': 'global',
            'action': 'status',
          });
          return {'effectivePaused': false};
        },
        repoWriteScope: true,
      );
      addTearDown(node.stop);
      final verifier = 'a' * 64;
      final loopback = Uri.parse('http://127.0.0.1:49152/oauth/callback');
      Future<http.Response> login(String handle) async {
        final start = await _get(
          node.base
              .resolve('/auth/operator/start')
              .replace(
                queryParameters: {
                  'handle': handle,
                  'format': 'json',
                  'port': loopback.port.toString(),
                  'handoff': hashSecret(verifier),
                },
              ),
        );
        expect(start.statusCode, 200, reason: start.body);
        final flow = jsonDecode(start.body) as Map;
        expect(world.parForms.values.last['scope'], 'atproto');
        final browser = await _followRedirects(
          world.client,
          Uri.parse(flow['authorizationUrl'] as String),
          cookies: {},
          stopBefore: loopback,
        );
        expect(browser.statusCode, 302);
        final uri = Uri.parse(browser.headers['location']!);
        expect(uri.queryParameters['state'], flow['flow']);
        expect(uri.queryParameters['iss'], node.base.origin);
        final code = uri.queryParameters['code']!;
        Future<http.Response> redeem(String secret, String binding) => http.get(
          node.base.resolve('/auth/result?flow=${flow['flow']}'),
          headers: {
            'authorization': 'Bearer $secret',
            'X-Devolve-Operator-Code': binding,
          },
        );
        expect((await redeem(verifier, 'incorrect')).statusCode, 403);
        expect((await redeem('b' * 64, code)).statusCode, 403);
        final result = await redeem(verifier, code);
        expect((await redeem(verifier, code)).statusCode, 410);
        return result;
      }

      expect((await login('bob.test')).statusCode, 403);
      final result = await login('alice.test');
      expect(result.statusCode, 200, reason: result.body);
      final token = jsonDecode(result.body)['session'] as String;
      final headers = {'authorization': 'Bearer $token'};
      Future<void> check(int status, Map<String, String> auth) async {
        final url = node.base.resolve('/operator/worker-http');
        final body = {'action': 'status', 'target': 'global'};
        expect(
          (await http.post(
            url,
            headers: auth,
            body: jsonEncode(body),
          )).statusCode,
          status,
        );
        if (status == 200) {
          expect(
            (await http.post(
              url,
              headers: auth,
              body: jsonEncode({...body, 'actor': 'did:plc:bob'}),
            )).statusCode,
            400,
          );
        }
        for (final path in ['/operator/moderation', '/operator/curation']) {
          expect(
            (await http.get(node.base.resolve(path), headers: auth)).statusCode,
            status,
          );
        }
      }

      expect(node.provider.sessionFor('did:plc:alice'), isNull);
      await check(401, {'authorization': 'Bearer gs_alice'});
      await check(401, {'authorization': 'Bearer op-secret'});
      await check(200, headers);
      admins.clear();
      await check(401, headers);
      admins.add('did:plc:alice');
      final logout = await http.delete(
        node.base.resolve('/operator/session'),
        headers: headers,
      );
      expect(logout.statusCode, 200);
      await check(401, headers);
    },
  );

  test('expired sessions and sessions from another AppView are rejected', () {
    const admins = ['did:plc:alice'];
    final sessions = OperatorSessions(admins);
    final expired = OperatorSessions(admins, lifetime: Duration.zero);
    expect(
      expired.authorized(expired.issue(admins.single)!['session'] as String),
      false,
    );
    final token = sessions.issue(admins.single)!['session'] as String;
    expect(OperatorSessions(admins).authorized(token), false);
    expect(OperatorSessions([]).issue(admins.single), isNull);
  });

  test(
    'web operator OAuth pins the callback and verifies the same DID grant',
    () async {
      final admins = ['did:plc:alice'];
      final origin = Uri.parse('https://admin.example.com');
      final callback = origin.resolve('/oauth/callback');
      final node = await AtprotoNode.start(
        world,
        adminDids: admins,
        operatorWebOrigin: origin,
      );
      addTearDown(node.stop);
      final verifier = 'c' * 64;
      Future<http.Response> start(String handle, Uri target) => _get(
        node.base
            .resolve('/auth/operator/start')
            .replace(
              queryParameters: {
                'handle': handle,
                'format': 'json',
                'return': target.toString(),
                'handoff': hashSecret(verifier),
              },
            ),
      );
      expect(
        (await start('alice.test', origin.resolve('/elsewhere'))).statusCode,
        400,
      );
      expect(
        (await start(
          'alice.test',
          Uri.https('another.example', callback.path),
        )).statusCode,
        400,
      );

      Future<http.Response> signIn(String handle) async {
        final started = await start(handle, callback);
        expect(started.statusCode, 200, reason: started.body);
        final flow = jsonDecode(started.body) as Map;
        expect(world.parForms.values.last['scope'], 'atproto');
        final browser = await _followRedirects(
          world.client,
          Uri.parse(flow['authorizationUrl'] as String),
          cookies: {},
          stopBefore: callback,
        );
        expect(browser.statusCode, 302, reason: browser.body);
        final redirect = Uri.parse(browser.headers['location']!);
        expect(redirect.origin, callback.origin);
        expect(redirect.path, callback.path);
        expect(redirect.queryParameters['state'], flow['flow']);
        expect(redirect.queryParameters['iss'], node.base.origin);
        final code = redirect.queryParameters['code']!;
        final result = node.base.resolve('/auth/result?flow=${flow['flow']}');
        final headers = {
          'Authorization': 'Bearer $verifier',
          'X-Devolve-Operator-Code': code,
        };
        expect(
          (await http.get(
            result,
            headers: {...headers, 'Authorization': 'Bearer ${'0' * 64}'},
          )).statusCode,
          403,
        );
        final reply = await http.get(result, headers: headers);
        expect((await http.get(result, headers: headers)).statusCode, 410);
        return reply;
      }

      expect((await signIn('bob.test')).statusCode, 403);
      final reply = await signIn('alice.test');
      expect(reply.statusCode, 200, reason: reply.body);
      final session = jsonDecode(reply.body) as Map;
      expect(session['did'], admins.single);
      final token = session['session'] as String;
      final endpoint = node.base.resolve('/operator/session');
      final headers = {'Authorization': 'Bearer $token'};
      expect(
        (await http.get(
          endpoint,
          headers: {'Authorization': 'Bearer gs_alice'},
        )).statusCode,
        401,
      );
      final verified = await http.get(endpoint, headers: headers);
      expect(verified.statusCode, 200);
      expect(jsonDecode(verified.body), {'did': admins.single});
      expect((await http.delete(endpoint, headers: headers)).statusCode, 200);
      expect((await http.get(endpoint, headers: headers)).statusCode, 401);
    },
  );

  test(
    'player OAuth hands off a one-time code and keeps repository credentials on AppView',
    () async {
      const publisher = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
      const storage = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
      const game = 'at://$publisher/$catalogCollection/3k2a222222223';
      const progress = 'com.example.chess.progress';
      final manifest = <String, dynamic>{
        r'$type': buildCollection,
        'name': 'Chess',
        'entry': 'index.html',
        'playerCollections': [progress],
        'files': [
          {
            'path': 'index.html',
            'blob': {
              r'$type': 'blob',
              'ref': {
                r'$link': fileCid([1]),
              },
              'mimeType': 'text/html',
              'size': 1,
            },
          },
        ],
      };
      final build = 'at://$storage/$buildCollection/${manifestKey(manifest)}';
      final buildCid = 'bafyrei${'a' * 52}';
      world.publicRecords[build] = {
        'uri': build,
        'cid': buildCid,
        'value': manifest,
      };
      final listing = <String, dynamic>{
        r'$type': catalogCollection,
        'name': 'Catalog Chess',
        'build': {'uri': build, 'cid': buildCid},
      };
      world.publicRecords[game] = {'uri': game, 'value': listing};
      final node = await AtprotoNode.start(
        world,
        allowedOrigins: ['https://games.example'],
        mintSession: (did, _) => 'gs_$did',
      );
      addTearDown(node.stop);
      final verifier = 'a' * 64;
      final returnTo = Uri.parse('https://games.example/g/chess');
      Future<http.Response> start(Uri target) => http.get(
        node.base
            .resolve('/auth/player/start')
            .replace(
              queryParameters: {
                'handle': 'alice.test',
                'format': 'json',
                'handoff': hashSecret(verifier),
                'return': target.toString(),
                'game': game,
                'scope': 'atproto repo:*',
              },
            ),
      );
      expect(
        (await start(Uri.parse('https://unlisted.example/'))).statusCode,
        400,
      );
      final started = await start(returnTo);
      expect(started.statusCode, 200, reason: started.body);
      const scopes = 'atproto repo:gg.devolve.world repo:$progress blob:*/*';
      expect(world.parForms.values.single['scope'], scopes);
      final clientId = world.parForms.values.single['client_id']!;
      expect(clientId, startsWith('${node.base}/oauth/player/'));
      expect(world.clientMetadata?['scope'], scopes);
      expect(world.clientMetadata?['client_name'], 'Chess');
      final flow = jsonDecode(started.body) as Map;
      final redirect = await _followRedirects(
        world.client,
        Uri.parse(flow['authorizationUrl'] as String),
        cookies: {},
        stopBefore: returnTo,
      );
      final location = Uri.parse(redirect.headers['location']!);
      expect(location.removeFragment(), returnTo);
      final handoff = Uri.splitQueryString(
        location.fragment,
      )['devolveOAuth']!.split('.');
      expect(handoff.first, flow['flow']);
      expect(location.toString(), isNot(contains('gs_')));
      Future<http.Response> redeem(String secret, [String? code]) => http.get(
        node.base.resolve('/auth/result?flow=${flow['flow']}'),
        headers: {
          'Authorization': 'Bearer $secret',
          'X-Devolve-Player-Code': ?code,
        },
      );
      expect((await redeem(verifier)).statusCode, 403);
      expect((await redeem('b' * 64, handoff.last)).statusCode, 403);
      final signedIn = await redeem(verifier, handoff.last);
      expect(signedIn.statusCode, 200, reason: signedIn.body);
      expect(jsonDecode(signedIn.body), {
        'status': 'ok',
        'did': 'did:plc:alice',
        'handle': 'alice.test',
        'pds': world.origin,
        'session': 'gs_did:plc:alice',
      });
      expect((await redeem(verifier, handoff.last)).statusCode, 410);

      final operation = node.base.resolve(
        '/auth/player/repo/com.atproto.repo.putRecord',
      );
      Future<http.Response> write(
        String did,
        String bearer, [
        String collection = progress,
      ]) => http.post(
        operation,
        headers: {
          'Authorization': 'Bearer $bearer',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'repo': did,
          'collection': collection,
          'rkey': 'main',
          'record': {'moves': 10},
        }),
      );
      expect((await write('did:plc:alice', 'wrong')).statusCode, 401);
      expect((await write('did:plc:bob', 'gs_did:plc:alice')).statusCode, 403);
      final forbidden = await write(
        'did:plc:alice',
        'gs_did:plc:alice',
        'app.bsky.feed.post',
      );
      expect(forbidden.statusCode, 403);
      expect(
        jsonDecode(forbidden.body)['error']['code'],
        'forbidden_collection',
      );
      expect(world.playerWrites, isEmpty);
      final written = await write('did:plc:alice', 'gs_did:plc:alice');
      expect(written.statusCode, 200, reason: written.body);
      expect(world.playerWrites.single['repo'], 'did:plc:alice');
      final loggedOut = await http.post(
        node.base.resolve('/ident/logout'),
        headers: {'Authorization': 'Bearer gs_did:plc:alice'},
      );
      expect(loggedOut.statusCode, 200);
      expect(
        (await write('did:plc:alice', 'gs_did:plc:alice')).statusCode,
        401,
      );
      expect(world.playerWrites, hasLength(1));
      listing['build'] = {'uri': build, 'cid': 'bafyrei${'b' * 52}'};
      expect((await start(returnTo)).statusCode, 400);
      expect(world.parForms, hasLength(1));

      const avatar = 'com.example.chess.avatar';
      final nextManifest = {
        ...manifest,
        'playerCollections': [avatar],
      };
      final nextBuild =
          'at://$storage/$buildCollection/${manifestKey(nextManifest)}';
      final nextCid = 'bafyrei${'c' * 52}';
      world.publicRecords[nextBuild] = {
        'uri': nextBuild,
        'cid': nextCid,
        'value': nextManifest,
      };
      listing['build'] = {'uri': nextBuild, 'cid': nextCid};
      // The fixture caches one client document at a time.
      world.clientMetadata = null;
      final updated = await start(returnTo);
      expect(updated.statusCode, 200, reason: updated.body);
      expect(world.parForms.values.last['client_id'], isNot(clientId));
      expect(
        world.parForms.values.last['scope'],
        'atproto repo:gg.devolve.world repo:$avatar blob:*/*',
      );
      final oldMetadata = jsonDecode(
        (await http.get(Uri.parse(clientId))).body,
      );
      expect(oldMetadata['scope'], scopes);
      final defaultMetadata = jsonDecode(
        (await http.get(node.base.resolve('/oauth/player.json'))).body,
      );
      expect(
        defaultMetadata['scope'],
        'atproto repo:gg.devolve.world blob:*/*',
      );
    },
  );

  test('worker sign-in yields only the verified player DID', () async {
    final node = await AtprotoNode.start(world);
    addTearDown(node.stop);
    final identity = await node.signIn(world, 'alice.test', playerOnly: true);
    expect(identity, {
      'status': 'ok',
      'purpose': 'player',
      'did': 'did:plc:alice',
    });
  });

  test(
    'standard OAuth sign-in returns verified DID, handle, and PDS',
    () async {
      final node = await AtprotoNode.start(world);
      addTearDown(node.stop);
      final result = await node.signIn(world, 'alice.test');
      expect(result['status'], 'ok');
      expect(result['did'], 'did:plc:alice');
      expect(result['handle'], 'alice.test');
      expect(result['pds'], world.origin);
    },
  );

  test('the node serves its OAuth client metadata and JWKS', () async {
    final node = await AtprotoNode.start(world);
    addTearDown(node.stop);
    final metadata =
        jsonDecode(await _read(node.base.resolve('/oauth/client.json')))
            as Map<String, dynamic>;
    expect(metadata['client_id'], '${node.base}/oauth/client.json');
    expect(metadata['application_type'], 'web');
    expect(metadata['token_endpoint_auth_method'], 'private_key_jwt');
    expect(metadata['redirect_uris'], ['${node.base}/auth/callback']);
    expect(metadata['scope'], startsWith('atproto rpc:gg.devolve.auth.createPublisherSession?aud='));
    final jwks =
        jsonDecode(await _read(node.base.resolve('/oauth/jwks.json')))
            as Map<String, dynamic>;
    final key = (jwks['keys'] as List).single as Map<String, dynamic>;
    expect(key['kty'], 'EC');
    expect(key['crv'], 'P-256');
    expect(key['alg'], 'ES256');
    expect(key['kid'], isNotEmpty);
    expect(key.containsKey('d'), isFalse, reason: 'private key leaked');
  });

  test('unknown handles and missing flows fail cleanly', () async {
    final node = await AtprotoNode.start(world);
    addTearDown(node.stop);

    final unknownHandle = await _get(
      node.base.replace(
        path: '/auth/start',
        queryParameters: {'handle': 'nobody.test', 'format': 'json'},
      ),
    );
    expect(unknownHandle.statusCode, 400);

    final missing = await _get(node.base.resolve('/auth/result?flow=none'));
    expect(missing.statusCode, 410);
  });

  test(
    'NodeAtprotoResolver blocks SSRF and malformed DIDs when allowPrivateNetwork is false',
    () async {
      final transport = SafeHttpClient();
      addTearDown(transport.close);
      final resolver = NodeAtprotoResolver(
        httpClient: transport,
        entrywayUrl: 'https://bsky.social',
        plcDirectoryUrl: 'https://plc.directory',
        allowPrivateNetwork: false,
      );
      for (final bad in [
        'did:web:localhost',
        'did:web:127.0.0.1',
        'did:web:169.254.169.254',
        'did:web:10.0.0.1',
        'did:web:evil.com@127.0.0.1',
        'did:plc:../etc/passwd',
      ]) {
        await expectLater(
          resolver.resolve(bad),
          throwsA(isA<Exception>()),
          reason: 'expected $bad to be rejected',
        );
      }
    },
  );

  test('did:web checks each redirect destination before fetching it', () async {
    final requests = <Uri>[];
    final client = MockClient((request) async {
      requests.add(request.url);
      if (request.url.path == '/.well-known/did.json') {
        return http.Response('', 302, headers: {'location': '/identity.json'});
      }
      return http.Response(
        '',
        302,
        headers: {'location': 'https://127.0.0.1/private.json'},
      );
    });
    final web = DidWebClient(client: client);
    addTearDown(web.close);
    await expectLater(
      web.get(Uri.parse('https://public.example/.well-known/did.json')),
      throwsA(isA<Exception>()),
    );
    expect(requests.map((uri) => uri.toString()), [
      'https://public.example/.well-known/did.json',
      'https://public.example/identity.json',
    ]);
  });

  test(
    'H1: OAuth callback & result reject missing or mismatched browser cookie',
    () async {
      final node = await AtprotoNode.start(world);
      addTearDown(node.stop);

      final startRes = await _get(
        node.base.replace(
          path: '/auth/start',
          queryParameters: {'handle': 'alice.test', 'format': 'json'},
        ),
      );
      expect(startRes.statusCode, 200);
      final startBody = jsonDecode(startRes.body) as Map<String, dynamic>;
      final continueUrl = Uri.parse(startBody['authorizationUrl'] as String);

      // Step 1: /auth/continue sets the cookie and returns 302 to AS.
      final cookies = <String, String>{};
      final contReq = http.Request('GET', continueUrl)..followRedirects = false;
      final contStream = await world.client.send(contReq);
      final contRes = await http.Response.fromStream(contStream);
      expect(contRes.statusCode, 302);
      _captureCookies(contRes, cookies);
      expect(cookies['devolve_oauth'], isNotEmpty);

      // Replaying /auth/continue fails (one-time).
      final replayCont = await _get(continueUrl);
      expect(replayCont.statusCode, 410);

      // Step 2: AS redirects to /auth/callback. Without the cookie -> 403!
      final asReq = http.Request('GET', Uri.parse(contRes.headers['location']!))
        ..followRedirects = false;
      final asRes = await http.Response.fromStream(
        await world.client.send(asReq),
      );
      expect(asRes.statusCode, 302);
      final callbackUrl = Uri.parse(asRes.headers['location']!);

      final noCookieCb = await _get(callbackUrl);
      expect(noCookieCb.statusCode, 403);
      expect(noCookieCb.body, contains('Browser session mismatch'));

      final wrongCookieCb = await _get(
        callbackUrl,
        cookieHeader: 'devolve_oauth=wrong-secret',
      );
      expect(wrongCookieCb.statusCode, 403);

      // With the real cookie -> 200!
      final okCb = await _get(
        callbackUrl,
        cookieHeader: _cookieHeader(cookies),
      );
      expect(okCb.statusCode, 200);

      // /auth/result without cookie -> 403 (and does NOT consume the flow).
      final noCookieResult = await _get(
        node.base.replace(
          path: '/auth/result',
          queryParameters: {'flow': startBody['flow'] as String},
        ),
      );
      expect(noCookieResult.statusCode, 403);

      // /auth/result with cookie -> 200.
      final okResult = await _get(
        node.base.replace(
          path: '/auth/result',
          queryParameters: {'flow': startBody['flow'] as String},
        ),
        cookieHeader: _cookieHeader(cookies),
      );
      expect(okResult.statusCode, 200);
      expect(
        (jsonDecode(okResult.body) as Map<String, dynamic>)['did'],
        'did:plc:alice',
      );
    },
  );

  test(
    'H1: popup origin delivers result via CSP-nonce postMessage and rejects disallowed origins',
    () async {
      final node = await AtprotoNode.start(
        world,
        allowedOrigins: const ['https://game.example'],
      );
      addTearDown(node.stop);

      final rejected = await _get(
        node.base.replace(
          path: '/auth/start',
          queryParameters: {
            'handle': 'alice.test',
            'origin': 'https://evil.example',
          },
        ),
      );
      expect(rejected.statusCode, 403);

      final cookies = <String, String>{};
      final popupRes = await _followRedirects(
        world.client,
        node.base.replace(
          path: '/auth/start',
          queryParameters: {
            'handle': 'alice.test',
            'origin': 'https://game.example',
          },
        ),
        cookies: cookies,
      );
      expect(popupRes.statusCode, 200);
      expect(
        popupRes.headers['content-security-policy'],
        startsWith("default-src 'none'; script-src 'nonce-"),
      );
      expect(popupRes.body, contains('window.opener.postMessage('));
      expect(popupRes.body, contains('"https://game.example"'));
      expect(popupRes.body, contains('did:plc:alice'));
    },
  );

  test('auth endpoints are 404 without the provider', () async {
    final store = AppViewStore.open(':memory:');
    final listener = SessionListener(
      store: store,
      throttle: IpThrottle(maxPerWindow: 1000),
    );
    await listener.start(port: 0);
    addTearDown(() async {
      await listener.close();
      store.close();
    });
    final response = await _get(
      Uri.parse('http://127.0.0.1:${listener.port}/auth/start'),
    );
    expect(response.statusCode, 404);
  });
}

Future<String> _read(Uri uri) async {
  final response = await _get(uri);
  expect(response.statusCode, 200, reason: uri.toString());
  return response.body;
}

Future<http.Response> _get(Uri uri, {String? cookieHeader}) async {
  final client = http.Client();
  try {
    return await client.get(uri, headers: {'cookie': ?cookieHeader});
  } finally {
    client.close();
  }
}

void _captureCookies(http.Response response, Map<String, String> cookies) {
  final raw = response.headers['set-cookie'];
  if (raw == null || raw.isEmpty) return;
  for (final part in raw.split(',')) {
    final pair = part.split(';').first.trim();
    final eq = pair.indexOf('=');
    if (eq <= 0) continue;
    final name = pair.substring(0, eq).trim();
    final value = pair.substring(eq + 1).trim();
    if (value.isEmpty) {
      cookies.remove(name);
    } else {
      cookies[name] = value;
    }
  }
}

String? _cookieHeader(Map<String, String> cookies) => cookies.isEmpty
    ? null
    : cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');

Future<http.Response> _followRedirects(
  http.Client client,
  Uri start, {
  required Map<String, String> cookies,
  Uri? stopBefore,
}) async {
  var current = start;
  for (var hop = 0; hop < 8; hop++) {
    final req = http.Request('GET', current)..followRedirects = false;
    final header = _cookieHeader(cookies);
    if (header != null) req.headers['cookie'] = header;
    final streamed = await client.send(req);
    final res = await http.Response.fromStream(streamed);
    _captureCookies(res, cookies);
    if (res.statusCode >= 300 && res.statusCode < 400) {
      final location = res.headers['location'];
      if (location == null) return res;
      current = current.resolve(location);
      if (stopBefore != null &&
          current.origin == stopBefore.origin &&
          current.path == stopBefore.path) {
        return res;
      }
      continue;
    }
    return res;
  }
  throw StateError('too many redirects');
}
