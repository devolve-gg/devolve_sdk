import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:devolve_node/devolve_node.dart';
import 'package:test/test.dart';
import 'package:http/http.dart' as http;
import 'package:devolve_node/src/authority_records.dart';
import 'package:devolve_node/src/worker_http_service.dart';

void main() {
  test('publisher authority lookup returns only a provisioned DID', () async {
    final vault = AuthorityStore.open(':memory:');
    addTearDown(vault.close);
    const did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
    const scope = 'g/did:plc:bbbbbbbbbbbbbbbbbbbbbbbb/3k2a222222223';
    var created = 0;
    final accounts = GameAuthorityAccounts(
      store: vault,
      checkPolicy: (_, _) async {},
      cipher: CredentialCipher.testKey(),
      guests: _FakeGuestHost((handle) async {
        created++;
        return GuestAccount(did: did, handle: handle, password: 'password');
      }),
    );
    final api = WorkerInternalApi.withAuthorities(
      authorities: accounts,
      writer: null,
      publisherToken: 'publisher-token',
      workerTokens: {'worker': 'worker-token'},
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen(api.handle);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final route = Uri.parse(
      'http://127.0.0.1:${server.port}/internal/publisher/game-authority',
    );
    Future<({int status, Map<String, dynamic> json})> lookup(
      String token,
    ) async {
      final res = await _req(
        client,
        'POST',
        route,
        token: token,
        body: {'scope': scope},
      );
      return (status: res.status, json: res.json!);
    }

    expect((await lookup('worker-token')).status, 401);
    expect((await lookup('publisher-token')).json, {'authorityDid': null});
    expect(created, 0);
    await accounts.ensureGameAuthority(scope);
    expect((await lookup('publisher-token')).json, {'authorityDid': did});
    expect(created, 1);
  });

  test(
    'parseWorkerInternalTokens parses multiple tokens and enforces length in prod',
    () {
      final parsed = parseWorkerInternalTokens({
        'WORKER_INTERNAL_TOKENS': 'w1:${'a' * 32}, w2:${'b' * 32}',
      }, isProduction: true);
      expect(parsed, {'w1': 'a' * 32, 'w2': 'b' * 32});

      expect(
        () => parseWorkerInternalTokens({
          'WORKER_INTERNAL_TOKENS': 'w1:short',
        }, isProduction: true),
        throwsFormatException,
      );
    },
  );

  test(
    '/operator/moderation CRUD for did, game, allow_did_web and /internal/worker/moderation 200 vs 304',
    () async {
      final store = AppViewStore.open(':memory:');
      addTearDown(store.close);
      final internal = WorkerInternalApi(
        store: store,
        workerTokens: {'worker-1': 'tok-worker-1'},
      );
      final operators = OperatorSessions(['did:plc:admin']);
      final token = operators.issue('did:plc:admin')!['session'] as String;
      final listener = SessionListener(
        store: store,
        throttle: IpThrottle(maxPerWindow: 100),
        operatorSessions: operators,
        workerInternal: internal,
      );
      await listener.start(port: 0, address: '127.0.0.1');
      addTearDown(listener.close);

      final base = Uri.parse('http://127.0.0.1:${listener.port}');
      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      // Unauthorized worker rejected with 401.
      final badRes = await _req(
        client,
        'GET',
        base.resolve('/internal/worker/moderation'),
        token: 'wrong',
      );
      expect(badRes.status, 401);

      // Operator adds a blocked DID, blocked game, and approved did:web.
      expect(
        (await _req(
          client,
          'POST',
          base.resolve('/operator/moderation'),
          token: token,
          body: {
            'kind': 'did',
            'target': 'did:plc:badactoraaaaaaaaaaaaaaaa',
            'note': 'spam',
          },
        )).status,
        200,
      );
      expect(
        (await _req(
          client,
          'POST',
          base.resolve('/operator/moderation'),
          token: token,
          body: {
            'kind': 'game',
            'target':
                'at://did:plc:pubaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/3k2a222222222',
          },
        )).status,
        200,
      );
      expect(
        (await _req(
          client,
          'POST',
          base.resolve('/operator/moderation'),
          token: token,
          body: {
            'kind': 'allow_did_web',
            'target': 'did:web:studio.example.com',
            'note': 'partner',
          },
        )).status,
        200,
      );

      // Operator GET with kind=allow_did_web returns only approved did:web entries.
      final listDidWeb = await _req(
        client,
        'GET',
        base.resolve('/operator/moderation?kind=allow_did_web'),
        token: token,
      );
      expect(listDidWeb.status, 200);
      expect((listDidWeb.json!['blocks'] as List).length, 1);

      // Worker fetches moderation snapshot -> 200 with revision.
      final snap1 = await _req(
        client,
        'GET',
        base.resolve('/internal/worker/moderation'),
        token: 'tok-worker-1',
      );
      expect(snap1.status, 200);
      final rev1 = snap1.json!['revision'] as int;
      expect(snap1.json!['blockedDids'], ['did:plc:badactoraaaaaaaaaaaaaaaa']);
      expect(snap1.json!['approvedDidWeb'], ['did:web:studio.example.com']);

      // Polling with same revision -> 304 Not Modified.
      final notMod = await _req(
        client,
        'GET',
        base.resolve('/internal/worker/moderation?since=$rev1'),
        token: 'tok-worker-1',
      );
      expect(notMod.status, 304);

      // Revoking did:web bumps revision monotonically -> 200 with updated list.
      expect(
        (await _req(
          client,
          'DELETE',
          base.resolve(
            '/operator/moderation?kind=allow_did_web&target=did:web:studio.example.com',
          ),
          token: token,
        )).status,
        200,
      );
      final snap2 = await _req(
        client,
        'GET',
        base.resolve('/internal/worker/moderation?since=$rev1'),
        token: 'tok-worker-1',
      );
      expect(snap2.status, 200);
      expect(snap2.json!['revision'] as int, greaterThan(rev1));
      expect(snap2.json!['approvedDidWeb'], isEmpty);
    },
  );

  test(
    '/internal/worker/authority provisions once, isolates from recovery_keys, reissues, and enforces blocks',
    () async {
      final store = AppViewStore.open(':memory:');
      addTearDown(store.close);
      final vault = AuthorityStore.open(':memory:');
      addTearDown(vault.close);
      final cipher = CredentialCipher.testKey();

      // Fake PDS for createAppPassword, createSession, refreshSession.
      var refreshCount = 0;
      final batches = <Map>[];
      var appPasswordCount = 0;
      var refuseAppPassword = false;
      var authorityDid = 'did:plc:authcreatedaaaaaaaaaaaaa';
      final fakePds = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => fakePds.close(force: true));
      fakePds.listen((request) async {
        final path = request.uri.path;
        if (path == '/xrpc/com.atproto.repo.applyWrites') {
          final body =
              jsonDecode(await utf8.decoder.bind(request).join()) as Map;
          batches.add(body);
          request.response.statusCode = batches.length == 1 ? 401 : 200;
          await request.response.close();
          return;
        }
        if (path == '/xrpc/com.atproto.server.revokeAppPassword') {
          request.response.statusCode = 200;
          await request.response.close();
          return;
        }
        if (path == '/xrpc/com.atproto.server.createAppPassword') {
          appPasswordCount++;
          if (refuseAppPassword) {
            request.response.statusCode = 503;
            await request.response.close();
            return;
          }
          request.response.statusCode = 200;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode({'password': 'app-pw-1'}));
          await request.response.close();
          return;
        }
        if (path == '/xrpc/com.atproto.server.createSession') {
          request.response.statusCode = 200;
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({
              'did': authorityDid,
              'accessJwt': 'scoped-access-1',
              'refreshJwt': 'scoped-refresh-1',
            }),
          );
          await request.response.close();
          return;
        }
        if (path == '/xrpc/com.atproto.server.refreshSession') {
          refreshCount++;
          request.response.statusCode = 200;
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({
              'did': authorityDid,
              'accessJwt': 'reissued-access-$refreshCount',
              'refreshJwt': 'reissued-refresh-$refreshCount',
            }),
          );
          await request.response.close();
          return;
        }
        request.response.statusCode = 404;
        await request.response.close();
      });

      final pdsUrl = Uri.parse('http://127.0.0.1:${fakePds.port}');
      final repoWriter = GuestRepoWriter(pdsUrl: pdsUrl);
      addTearDown(repoWriter.close);
      final tokenIssuer = GuestTokenIssuer(
        repo: repoWriter,
        cipher: cipher,
        requireAppPassword: true,
      );
      var createCalls = 0;
      final creationStarted = Completer<void>();
      final finishCreation = Completer<void>();
      final fakeGuests = _FakeGuestHost((handle) async {
        createCalls++;
        if (!creationStarted.isCompleted) creationStarted.complete();
        await finishCreation.future;
        return GuestAccount(
          did: authorityDid,
          handle: handle,
          password: 'master-pw',
          accessJwt: 'master-access',
          refreshJwt: 'master-refresh',
        );
      });

      const pubDid = 'did:plc:publisher222222222222222';
      const gameTid = '3k2a222222222';
      const scope = 'g/$pubDid/$gameTid';
      const secondGameTid = '3k2a444444444';
      const secondScope = 'g/$pubDid/$secondGameTid';

      final authorities = GameAuthorityAccounts(
        store: vault,
        checkPolicy: (publisher, game) => _checkPolicy(store, publisher, game),
        guests: fakeGuests,
        tokenIssuer: tokenIssuer,
        cipher: cipher,
        verifyGameExists: (did, tid) async =>
            did == pubDid &&
            (tid == gameTid || tid == secondGameTid || tid == '3k2a555555555'),
      );
      final writeHttp = http.Client();
      addTearDown(writeHttp.close);
      // Pausing external worker HTTP must leave provisioning, moderation and
      // authority record writes available throughout this integration test.
      final outbound = WorkerHttpService(vault, cipher, (_, _) async => []);
      outbound.controls.command(pubDid, {
        'action': 'pause', 'target': 'global', 'reason': 'incident',
      });
      final internal = WorkerInternalApi.withAuthorities(
        workerHttp: outbound,
        writer: AuthorityRecordWriter(authorities, pdsUrl, writeHttp),
        authorities: authorities,
        workerTokens: {'w1': 'tok-w1'},
      );
      final listener = SessionListener(
        store: store,
        throttle: IpThrottle(maxPerWindow: 100),
        workerInternal: internal,
      );
      await listener.start(port: 0, address: '127.0.0.1');
      addTearDown(listener.close);

      final base = Uri.parse('http://127.0.0.1:${listener.port}');
      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      // 1. Read-only before provisioning -> 404.
      final roBefore = await _req(
        client,
        'POST',
        base.resolve('/internal/worker/authority'),
        token: 'tok-w1',
        body: {'scope': scope, 'provision': false},
      );
      expect(roBefore.status, 404);

      // 2. Non-existent game rejected with 404.
      final missingGame = await _req(
        client,
        'POST',
        base.resolve('/internal/worker/authority'),
        token: 'tok-w1',
        body: {'scope': 'g/$pubDid/3k2a333333333', 'ensure': true},
      );
      expect(missingGame.status, 404);

      // 3. Unapproved did:web rejected with 403.
      final unapprovedWeb = await _req(
        client,
        'POST',
        base.resolve('/internal/worker/authority'),
        token: 'tok-w1',
        body: {'scope': 'g/did:web:evil.example.com/$gameTid', 'ensure': true},
      );
      expect(unapprovedWeb.status, 403);

      // Hold account creation open while another worker session and an
      // account-only caller join the same in-flight request.
      final request = authorities.issueWorkerSession(scope);
      await creationStarted.future;
      final ensured = authorities.ensureGameAuthority(scope);
      final joinedSession = authorities.issueWorkerSession(scope);
      finishCreation.complete();
      final response = await request;
      expect(await ensured, response.did);
      expect(createCalls, 1);
      expect(response.did, 'did:plc:authcreatedaaaaaaaaaaaaa');
      expect(response.accessJwt, 'scoped-access-1');
      expect((await joinedSession).accessJwt, 'scoped-access-1');
      expect(appPasswordCount, 1);
      await authorities.ensureGameAuthority(scope);
      expect(refreshCount, 0);

      // Authority DID has NO row in recovery_keys (unreachable from /ident/recover or /ident/link).
      expect(store.recoveryKeyFor('did:plc:authcreatedaaaaaaaaaaaaa'), isNull);
      expect(
        store
            .linkIdentity(
              blueskyDid: 'did:plc:bskyuseraaaaaaaaaaaaaaaa',
              guestDid: 'did:plc:authcreatedaaaaaaaaaaaaa',
              via: 'device_key',
            )
            .ok,
        isFalse,
      );

      // 5. Read-only after provisioning -> 200 {did, pdsUrl} with no accessJwt.
      final roAfter = await _req(
        client,
        'POST',
        base.resolve('/internal/worker/authority'),
        token: 'tok-w1',
        body: {'scope': scope, 'provision': false},
      );
      expect(roAfter.status, 200);
      expect(roAfter.json!['did'], 'did:plc:authcreatedaaaaaaaaaaaaa');
      expect(roAfter.json!.containsKey('accessJwt'), isFalse);

      // The network API refuses requests for raw sessions.
      final reissued = await _req(
        client,
        'POST',
        base.resolve('/internal/worker/authority'),
        token: 'tok-w1',
        body: {'scope': scope, 'provision': true},
      );
      expect(reissued.status, 400);
      expect(reissued.json!.containsKey('accessJwt'), isFalse);
      expect(
        (await authorities.issueWorkerSession(scope)).accessJwt,
        'reissued-access-1',
      );
      expect(refreshCount, 1);

      const world = '$pubDid/$gameTid';
      Map<String, dynamic> write(String collection, String key) => {
        'collection': collection,
        'rkey': key,
        'value': {r'$type': collection, 'world': world},
      };
      Future<int> commit(List<Map<String, dynamic>> writes) async =>
          (await _req(
            client,
            'POST',
            base.resolve('/internal/worker/records'),
            token: 'tok-w1',
            body: {'scope': scope, 'worldKey': world, 'writes': writes},
          )).status;
      expect(await commit([write('com.atproto.repo.putRecord', 'abc')]), 400);
      expect(await commit([write('gg.devolve.world', 'abc')]), 400);
      expect(
        await commit([write('gg.devolve.game.catalog', 'another-world')]),
        400,
      );
      expect(batches, isEmpty);

      // Private Wasm checkpoints round-trip in authority.db without touching PDS.
      final emptyLoad = await _req(
        client,
        'POST',
        base.resolve('/internal/worker/checkpoint'),
        token: 'tok-w1',
        body: {'scope': scope, 'worldKey': world, 'op': 'load'},
      );
      expect(emptyLoad.status, 200);
      expect(emptyLoad.json!['checkpoint'], isNull);

      final savedCheckpoint = await _req(
        client,
        'POST',
        base.resolve('/internal/worker/checkpoint'),
        token: 'tok-w1',
        body: {
          'scope': scope,
          'worldKey': world,
          'op': 'save',
          'bytes': base64Encode([1, 2, 3, 4]),
          'isBinary': true,
        },
      );
      expect(savedCheckpoint.status, 200);
      expect(batches, isEmpty);

      final loadedCheckpoint = await _req(
        client,
        'POST',
        base.resolve('/internal/worker/checkpoint'),
        token: 'tok-w1',
        body: {'scope': scope, 'worldKey': world, 'op': 'load'},
      );
      expect(loadedCheckpoint.status, 200);
      expect(loadedCheckpoint.json!['isBinary'], isTrue);
      expect(base64Decode(loadedCheckpoint.json!['checkpoint'] as String), [
        1,
        2,
        3,
        4,
      ]);
      final writes = [
        write('org.example.match', 'one'),
        write('org.example.match', 'two'),
      ];
      expect(await commit(writes), 200);
      expect(batches.length, 2);
      expect(batches.last['repo'], authorityDid);
      expect(batches.last['writes'], [
        for (final item in writes)
          {r'$type': 'com.atproto.repo.applyWrites#update', ...item},
      ]);
      expect(refreshCount, 3);
      expect(await commit(writes), 200);
      expect(refreshCount, 3);
      // A failed first token exchange leaves the account available for retry.
      authorityDid = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
      refuseAppPassword = true;
      await expectLater(
        authorities.issueWorkerSession(secondScope),
        throwsA(isA<GuestRepoException>()),
      );
      expect(await authorities.ensureGameAuthority(secondScope), authorityDid);
      expect(vault.guestCredentialFor(authorityDid)!.refreshToken, isEmpty);
      refuseAppPassword = false;
      final recovered = await authorities.issueWorkerSession(secondScope);
      expect(recovered.did, authorityDid);
      expect(recovered.accessJwt, 'scoped-access-1');
      expect(createCalls, 2);

      // Startup can prepare a third game without requesting worker credentials.
      authorityDid = 'did:plc:cccccccccccccccccccccccc';
      final sessionsBeforeEnsure = appPasswordCount;
      for (var i = 0; i < 2; i++) {
        final ready = await _req(
          client,
          'POST',
          base.resolve('/internal/worker/authority'),
          token: 'tok-w1',
          body: {'scope': 'g/$pubDid/3k2a555555555', 'ensure': true},
        );
        expect(ready.status, 200);
        expect(ready.json, {'did': authorityDid, 'pdsUrl': pdsUrl.toString()});
      }
      expect(createCalls, 3);
      expect(appPasswordCount, sessionsBeforeEnsure);

      // 7. Blocking the publisher rejects authority issuance with 403.
      store.setModerationBlock(kind: 'did', target: pubDid);
      final blocked = await _req(
        client,
        'POST',
        base.resolve('/internal/worker/authority'),
        token: 'tok-w1',
        body: {'scope': scope, 'ensure': true},
      );
      expect(blocked.status, 403);
      expect(await commit(writes), 403);
    },
  );

  test(
    'ensure alone creates reusable credentials and retries failed creation',
    () async {
      final store = AppViewStore.open(':memory:');
      addTearDown(store.close);
      final vault = AuthorityStore.open(':memory:');
      addTearDown(vault.close);
      final cipher = CredentialCipher.testKey();
      var calls = 0;
      final accounts = GameAuthorityAccounts(
        store: vault,
        checkPolicy: (publisher, game) => _checkPolicy(store, publisher, game),
        cipher: cipher,
        guests: _FakeGuestHost((handle) async {
          if (++calls == 1) {
            throw const GuestAccountException('PDS unavailable');
          }
          return GuestAccount(
            did: 'did:plc:authcreatedaaaaaaaaaaaaa',
            handle: handle,
            password: 'password',
          );
        }),
      );
      const publisher = 'did:plc:publisher222222222222222';
      const scope = 'g/$publisher/3k2a222222222';
      await expectLater(
        accounts.ensureGameAuthority(scope),
        throwsA(isA<GuestAccountException>()),
      );
      expect(await accounts.lookup(scope), isNull);
      final did = await accounts.ensureGameAuthority(scope);
      final credential = vault.guestCredentialFor(did)!;
      expect(
        cipher.decrypt(did, credential.password, purpose: 'password'),
        'password',
      );
      expect(credential.refreshToken, isEmpty);
      expect(await accounts.ensureGameAuthority(scope), did);
      expect(calls, 2);

      store.setModerationBlock(kind: 'did', target: publisher);
      await expectLater(
        accounts.ensureGameAuthority(scope),
        throwsA(
          isA<GameAuthorityException>().having(
            (e) => e.code,
            'code',
            'publisher_blocked',
          ),
        ),
      );
    },
  );
}

Future<void> _checkPolicy(
  AppViewStore store,
  String publisher,
  String game,
) async {
  if (store.isDidBlocked(publisher)) {
    throw const GameAuthorityException(403, 'publisher_blocked');
  }
  if (store.isGameBlocked(game)) {
    throw const GameAuthorityException(403, 'game_blocked');
  }
  if (publisher.startsWith('did:web:') && !store.isDidWebApproved(publisher)) {
    throw const GameAuthorityException(403, 'did_web_unapproved');
  }
}

class _FakeGuestHost implements GuestAccountHost {
  _FakeGuestHost(this._create);
  final Future<GuestAccount> Function(String handle) _create;
  @override
  Future<GuestAccount> createAccount(String handle) => _create(handle);
}

Future<({int status, Map<String, dynamic>? json})> _req(
  HttpClient client,
  String method,
  Uri url, {
  String? token,
  Map<String, dynamic>? body,
}) async {
  final req = await client.openUrl(method, url);
  if (token != null) {
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
  }
  if (body != null) {
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode(body));
  }
  final res = await req.close();
  final raw = await utf8.decoder.bind(res).join();
  return (
    status: res.statusCode,
    json: raw.isEmpty ? null : jsonDecode(raw) as Map<String, dynamic>,
  );
}
