import 'dart:convert';
import 'dart:io';

import 'package:devolve_multiplayer_runtime/src/common.dart';
import 'package:devolve_multiplayer_runtime/multiplayer_runtime.dart';
import 'package:test/test.dart';

void main() {
  const scope = 'g/did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/3k2a222222222';
  const worldKey = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb/3k2a333333333';
  const authDid = 'did:plc:cccccccccccccccccccccccc';
  const collection = 'org.example.match';

  test('legacy worker settings stop startup with migration guidance', () {
    for (final setting in ['WORKER_AUTHORITY_NODE', 'WORKER_INTERNAL_TOKEN']) {
      expect(
        () => MultiplayerRuntime({setting: 'obsolete-value'}),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains(setting),
              contains('WORKER_AUTHORITY_URL'),
              contains('WORKER_MODERATION_URL'),
              isNot(contains('obsolete-value')),
            ),
          ),
        ),
      );
    }
  });

  test('each configured service requires its own URL and token', () {
    for (final role in ['AUTHORITY', 'MODERATION']) {
      final url = 'WORKER_${role}_URL';
      final token = 'WORKER_${role}_TOKEN';
      expect(
        () => MultiplayerRuntime({url: 'https://service.example'}),
        throwsFormatException,
      );
      expect(
        () => MultiplayerRuntime({token: 'service-secret'}),
        throwsFormatException,
      );
    }
  });

  test(
    'workers provision through the authority, store checkpoints privately and commit custom records',
    () async {
      final pds = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => pds.close(force: true));
      final pdsRequests = <Uri>[];
      pds.listen((request) async {
        pdsRequests.add(request.uri);
        request.response.statusCode = 404;
        await request.response.close();
      });

      final service = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => service.close(force: true));
      final lookups = <Map>[];
      final commits = <List>[];
      Map? savedCheckpoint;
      service.listen((request) async {
        expect(request.method, 'POST');
        expect(
          request.headers.value(HttpHeaders.authorizationHeader),
          'Bearer worker-secret',
        );
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        expect(body['scope'], scope);
        if (request.uri.path == '/internal/worker/authority') {
          lookups.add(body);
          if (body['ensure'] == true) {
            request.response.write(
              jsonEncode({
                'did': authDid,
                'pdsUrl': 'http://127.0.0.1:${pds.port}',
              }),
            );
          } else {
            request.response.statusCode = 404;
            request.response.write('{"error":"not_provisioned"}');
          }
        } else if (request.uri.path == '/internal/worker/checkpoint') {
          expect(body['worldKey'], worldKey);
          if (body['op'] == 'load') {
            request.response.write(
              jsonEncode({
                'checkpoint': savedCheckpoint?['bytes'],
                if (savedCheckpoint != null)
                  'isBinary': savedCheckpoint!['isBinary'],
              }),
            );
          } else {
            expect(body['op'], 'save');
            savedCheckpoint = body;
            request.response.write('{"ok":true}');
          }
        } else {
          expect(request.uri.path, '/internal/worker/records');
          expect(body['worldKey'], worldKey);
          final writes = body['writes'] as List;
          commits.add(writes);
          request.response.write('{"ok":true}');
        }
        await request.response.close();
      });

      final runtime = MultiplayerRuntime({
        'WORKER_AUTHORITY_URL': 'http://127.0.0.1:${service.port}',
        'WORKER_AUTHORITY_TOKEN': 'worker-secret',
        'WORKER_ALLOW_PRIVATE_NETWORK': 'true',
      });
      addTearDown(runtime.close);
      final persistence = AuthorityWorldPersistence(runtime.authorities);
      expect(await persistence.loadWorldState(scope, worldKey), isNull);
      expect(pdsRequests, isEmpty);
      await persistence.ensureGameAuthority(scope);
      expect(await persistence.loadWorldState(scope, worldKey), isNull);
      await persistence.writeRecords(scope, worldKey, [
        {
          'value': {'turn': 7},
        },
      ]);
      final restored = await persistence.loadWorldState(scope, worldKey);
      expect(restored!.isBinary, isFalse);
      expect(jsonDecode(utf8.decode(restored.bytes)), {'turn': 7});

      await persistence.writeRecords(scope, worldKey, [
        for (final key in ['one', 'two'])
          {
            'collection': collection,
            'rkey': key,
            'value': {'score': 42},
          },
      ]);
      expect(lookups, [
        {'scope': scope, 'ensure': true},
      ]);
      expect(pdsRequests, isEmpty);
      expect(commits, hasLength(1));
      expect(commits.last.map((w) => w['rkey']), ['one', 'two']);
      for (final write in commits.last) {
        expect(write['value']['world'], worldKey);
        expect(write['value']['score'], 42);
      }
    },
  );

  test(
    'a refused commit never requests a PDS session or retries directly',
    () async {
      final service = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => service.close(force: true));
      final paths = <String>[];
      service.listen((request) async {
        paths.add(request.uri.path);
        await request.drain<void>();
        request.response.statusCode = 401;
        request.response.write('{"error":"unauthorized"}');
        await request.response.close();
      });
      final authorities = Authorities(
        nodeOrigin: 'http://127.0.0.1:${service.port}',
        internalToken: 'revoked',
        allowPrivateNetwork: true,
      );
      addTearDown(authorities.close);
      await expectLater(
        AuthorityWorldPersistence(authorities).writeRecords(scope, worldKey, [
          {
            'collection': collection,
            'value': {'score': 42},
          },
        ]),
        throwsA(isA<RpcError>().having((e) => e.status, 'status', 401)),
      );
      expect(paths, ['/internal/worker/records']);
    },
  );

  test(
    'the hourly record budget is enforced before sending a commit',
    () async {
      final service = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => service.close(force: true));
      var commits = 0;
      service.listen((request) async {
        await request.drain<void>();
        expect(request.uri.path, '/internal/worker/records');
        commits++;
        request.response.write('{"ok":true}');
        await request.response.close();
      });
      final authorities = Authorities(
        nodeOrigin: 'http://127.0.0.1:${service.port}',
        internalToken: 'worker-secret',
        allowPrivateNetwork: true,
      );
      addTearDown(authorities.close);
      final persistence = AuthorityWorldPersistence(authorities);
      Future<void> write(int i) => persistence.writeRecords(scope, worldKey, [
        {
          'collection': collection,
          'rkey': 'm-$i',
          'value': {'i': i},
        },
      ]);
      const limit = AuthorityWorldPersistence.maxRecordsPerWorldHourly;
      for (var i = 0; i < limit; i++) {
        await write(i);
      }
      await expectLater(
        write(limit),
        throwsA(isA<Refused>().having((e) => e.status, 'status', 429)),
      );
      expect(commits, limit);
    },
  );

  test(
    'ModerationSync polls /internal/worker/moderation, handles 304, and evicts newly blocked DIDs and games',
    () async {
      var rev = 10;
      var blockedDids = <String>[];
      var blockedGames = <String>[];
      var approvedDidWeb = <String>['did:web:partner.example.com'];

      final fakeAppview = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => fakeAppview.close(force: true));
      fakeAppview.listen((request) async {
        if (request.uri.path == '/internal/worker/moderation') {
          if (request.uri.queryParameters['since'] == '$rev') {
            request.response.statusCode = HttpStatus.notModified;
            await request.response.close();
            return;
          }
          request.response.statusCode = 200;
          request.response.write(
            jsonEncode({
              'revision': rev,
              'blockedDids': blockedDids,
              'blockedGames': blockedGames,
              'approvedDidWeb': approvedDidWeb,
            }),
          );
          await request.response.close();
          return;
        }
        request.response.statusCode = 404;
        await request.response.close();
      });

      final evictedDids = <String>[];
      final evictedGames = <String>[];
      final sync = ModerationSync(
        nodeOrigin: 'http://127.0.0.1:${fakeAppview.port}',
        internalToken: 'worker-secret',
        onDidBlocked: (did) async => evictedDids.add(did),
        onGameBlocked: (game) async => evictedGames.add(game),
      );
      addTearDown(sync.close);

      await sync.syncNow();
      expect(sync.revision, 10);
      expect(sync.isDidWebApproved('did:web:partner.example.com'), isTrue);
      expect(evictedDids, isEmpty);

      // 304 Not Modified keeps state intact and triggers no evictions.
      await sync.syncNow();
      expect(sync.revision, 10);

      // New blocks arrive on revision 11 -> callbacks fire for newly blocked targets.
      rev = 11;
      blockedDids = ['did:plc:badactoraaaaaaaaaaaaaaaa'];
      blockedGames = [
        'at://did:plc:pubaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/3k2a222222222',
      ];
      await sync.syncNow();
      expect(sync.revision, 11);
      expect(sync.isDidBlocked('did:plc:badactoraaaaaaaaaaaaaaaa'), isTrue);
      expect(evictedDids, ['did:plc:badactoraaaaaaaaaaaaaaaa']);
      expect(evictedGames, [
        'at://did:plc:pubaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/3k2a222222222',
      ]);
    },
  );
}
