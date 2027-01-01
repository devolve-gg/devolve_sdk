import 'dart:convert';
import 'dart:io';

import 'package:devolve_credentials/devolve_credentials.dart';
import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:devolve_publisher_cli/src/auth.dart';
import 'package:devolve_publisher_cli/src/build_repositories.dart';
import 'package:devolve_publisher_cli/src/context.dart';
import 'package:devolve_publisher_cli/src/failure.dart';
import 'package:devolve_publisher_cli/src/storage/cli_state.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'cli_fixture.dart' show writeTestKey;

const owner = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
const storage = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
final appview = Uri.https('appview.example.com');
final pds = Uri.https('storage.example.com');

class StorageResolver implements IdentityResolver {
  @override
  Future<ResolvedIdentity> resolve(String input) async {
    expect([storage, pds.host], contains(input));
    return ResolvedIdentity(did: storage, handle: pds.host, pds: pds.origin);
  }
}

void main() {
  late Context context;
  late CliState state;
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('build-repo-');
    addTearDown(() => dir.delete(recursive: true));
    context = Context('test', dir.path, {
      'gateway': Uri.https('games.example.com'),
      'publisher': appview,
    });
    final key = await writeTestKey(dir);
    state = await CliState.open(
      context,
      vault: CredentialVault(dir, 'publisher-test', keyFile: key),
    );
    addTearDown(() => state.close());
  });

  ReleaseRepository catalog(http.Client client) => ReleaseRepository(
    HubCredentials.delegated(
      did: owner,
      pdsUrl: Uri.https('publisher.example.com'),
    ),
    client,
    client,
  );

  BuildRepositories automated(http.Client client) => BuildRepositories(
    state,
    appview,
    client,
    (_) async => fail('Unexpected browser approval'),
    nonInteractive: true,
    resolver: StorageResolver(),
  );

  test(
    'automation stops before requesting hosted or secondary account consent',
    () async {
      final client = MockClient(
        (_) async => fail('Unexpected approval request'),
      );
      final builds = automated(client);
      final primary = catalog(client);
      final denied = throwsA(
        isA<CliFailure>().having(
          (failure) => failure.code,
          'code',
          'interaction_required',
        ),
      );
      await expectLater(
        builds.onPds(
          pds,
          primary,
          linkedPds: pds,
          askAccount: () => fail('Unexpected account prompt'),
        ),
        denied,
      );
      await expectLater(builds.selectAccount(storage, primary), denied);
    },
  );

  for (final answer in ['', 'pds.studio.example']) {
    test(
      'size prompt retries the whole preview at the chosen PDS ($answer)',
      () async {
        final client = MockClient(
          (_) async => fail('Unexpected network request'),
        );
        final primary = catalog(client);
        final suggested = Uri.https(defaultBundlePds);
        final expectedHost = answer.isEmpty ? defaultBundlePds : answer;
        final attempts = <String>[];
        final (selected, draft) = await previewAtDestination(
          primary,
          suggestedPds: suggested,
          upload: (repo) async {
            attempts.add(repo.pds.host);
            if (repo == primary)
              throw const BlobLimitException('movie.bin too large');
            return {'release': 'ready'};
          },
          prompt: (message, defaultPds) {
            expect(message, contains('movie.bin'));
            expect(defaultPds, defaultBundlePds);
            return answer;
          },
          choose: (address) async {
            expect(address, expectedHost);
            return ReleaseRepository(
              HubCredentials.delegated(
                did: storage,
                pdsUrl: bundlePdsOrigin(address),
              ),
              client,
              client,
            );
          },
        );
        expect(selected.pds.host, expectedHost);
        expect(attempts, [primary.pds.host, expectedHost]);
        expect(draft['release'], 'ready');
      },
    );
  }

  test(
    'errors without consent or unrelated to file size never retry',
    () async {
      final primary = catalog(
        MockClient((_) async => fail('Unexpected network request')),
      );
      const limit = BlobLimitException('too large');
      const offline = PublishingException('offline');
      for (final error in [limit, offline]) {
        for (final interactive in [false, true]) {
          var prompts = 0;
          await expectLater(
            previewAtDestination(
              primary,
              suggestedPds: pds,
              upload: (_) async => throw error,
              choose: (_) async => fail('Unexpected retry'),
              prompt: interactive
                  ? (_, _) {
                      prompts++;
                      return null;
                    }
                  : null,
            ),
            throwsA(same(error)),
          );
          expect(prompts, interactive && error == limit ? 1 : 0);
        }
      }
    },
  );

  test(
    'hosted consent is lazy, owner-bound and reusable with the old link format',
    () async {
      final flow = 'a' * 24;
      final browser = appview.resolve('/auth/continue?flow=$flow');
      var approvals = 0;
      var exchanges = 0;
      late String challenge;
      final client = MockClient((req) async {
        expect(req.url.origin, appview.origin);
        switch (req.url.path) {
          case '/auth/publisher/start':
            expect(req.url.queryParameters['handle'], owner);
            challenge = req.url.queryParameters['handoff']!;
            return http.Response(
              jsonEncode({
                'flow': flow,
                'authorizationUrl': browser.toString(),
              }),
              200,
            );
          case '/auth/result':
            expect(
              hashSecret(req.headers['authorization']!.substring(7)),
              challenge,
            );
            return http.Response(
              jsonEncode({'did': owner, 'expiresAt':DateTime.now().toUtc().add(const Duration(hours:1)).toIso8601String(), 'session': 'pub_ttttttttttttttttttttttttttttttttttttttttttt'}),
              200,
            );
          case '/ident/hosted-publisher':
            if (req.headers['authorization'] == 'Bearer gs_expired')
              return http.Response('{}', 401);
            expect(req.headers['authorization'], 'Bearer pub_ttttttttttttttttttttttttttttttttttttttttttt');
            exchanges++;
            return http.Response(
              jsonEncode({
                'did': storage,
                'accessJwt': 'test-jwt',
                'pdsUrl': pds.origin,
              }),
              200,
            );
          default:
            fail('Unexpected request');
        }
      });
      final builds = BuildRepositories(state, appview, client, (url) async {
        expect(url, browser);
        approvals++;
      });
      final primary = catalog(client);
      state.db.execute("INSERT INTO settings VALUES ('hosted_session', ?)", [
        await state.vault.seal(
          'hosted/${state.credentials.uri.pathSegments.last}/${appview.origin}',
          jsonEncode({'did': owner, 'expiresAt':DateTime.now().toUtc().add(const Duration(hours:1)).toIso8601String(), 'session': 'gs_expired'}),
        ),
      ]);
      String noPrompt() => fail('Unexpected account prompt');
      expect(
        await builds.onPds(
          primary.pds,
          primary,
          linkedPds: primary.pds,
          askAccount: noPrompt,
        ),
        same(primary),
      );
      expect(await builds.forRead(owner, primary), isNull);
      expect(approvals, 0);
      await expectLater(
        automated(
          client,
        ).onPds(pds, primary, linkedPds: pds, askAccount: noPrompt),
        throwsA(
          isA<CliFailure>().having(
            (failure) => failure.code,
            'code',
            'interaction_required',
          ),
        ),
      );
      expect(
        (await builds.onPds(
          pds,
          primary,
          linkedPds: pds,
          askAccount: noPrompt,
        )).did,
        storage,
      );
      final unattended = automated(client);
      expect(
        (await unattended.onPds(
          pds,
          primary,
          linkedPds: pds,
          askAccount: noPrompt,
        )).did,
        storage,
      );
      final receiptRepo = await unattended.forRead(
        storage,
        primary,
        hostedPds: pds.origin,
      );
      expect(receiptRepo!.pds.origin, pds.origin);
      expect(receiptRepo.authorized, same(client));
      expect(approvals, 1);
      expect(exchanges, 2);
      final raw =
          state.db
                  .select(
                    "SELECT value FROM settings WHERE name='hosted_session'",
                  )
                  .single['value']
              as String;
      expect(CredentialVault.isSealed(raw), isTrue);
      expect(raw, isNot(contains('pub_ttttttttttttttttttttttttttttttttttttttttttt')));
      final wrong = Uri.https('other.example.com');
      await expectLater(
        builds.onPds(wrong, primary, linkedPds: wrong, askAccount: noPrompt),
        throwsA(isA<PublishingException>()),
      );
    },
  );

  test(
    'another account authorizes build writes only, with independent public reads and logout',
    () async {
      late Map<String, String> par;
      var approvals = 0;
      final client = MockClient((req) async {
        expect(req.url.origin, pds.origin);
        http.Response reply(Json value, [int status = 200]) =>
            http.Response(jsonEncode(value), status);
        switch (req.url.path) {
          case '/.well-known/oauth-protected-resource':
            return reply({
              'authorization_servers': [pds.origin],
            });
          case '/.well-known/oauth-authorization-server':
            return reply({
              'issuer': pds.origin,
              'authorization_endpoint': '$pds/authorize',
              'token_endpoint': '$pds/token',
              'pushed_authorization_request_endpoint': '$pds/par',
            });
          case '/par':
            par = Uri.splitQueryString(req.body);
            expect(par['scope'], buildScope);
            expect(par['scope'], isNot(contains('catalog')));
            return reply({
              'request_uri': 'urn:test:authorize',
              'expires_in': 90,
            }, 201);
          case '/token':
            return reply({
              'access_token': 'test-access',
              'token_type': 'DPoP',
              'scope': buildScope,
              'sub': storage,
              'expires_in': 3600,
              'refresh_token': 'test-refresh',
            });
          case '/xrpc/com.atproto.repo.getRecord':
            expect(req.headers.containsKey('authorization'), false);
            expect(req.url.queryParameters['repo'], storage);
            return reply({'error': 'RecordNotFound'}, 400);
          case '/xrpc/com.atproto.repo.uploadBlob':
            expect(req.headers['authorization'], 'DPoP test-access');
            expect(req.headers['dpop'], isNotEmpty);
            return reply({});
          default:
            fail('Unexpected path ${req.url.path}');
        }
      });
      await state.credentials.writeAsString('primary session sentinel');
      final builds = BuildRepositories(state, appview, client, (url) async {
        approvals++;
        final callback = Uri.parse(par['redirect_uri']!).replace(
          queryParameters: {
            'iss': pds.origin,
            'code': 'test-code',
            'state': par['state']!,
          },
        );
        expect((await http.get(callback)).statusCode, 200);
      }, resolver: StorageResolver());
      final primary = catalog(client);
      await expectLater(
        builds.onPds(
          Uri.https('different.example.com'),
          primary,
          linkedPds: null,
          askAccount: () => storage,
        ),
        throwsA(isA<PublishingException>()),
      );
      expect(approvals, 0);
      final selected = await builds.onPds(
        pds,
        primary,
        linkedPds: null,
        askAccount: () => pds.host,
      );
      expect(selected.did, storage);
      expect(
        (await selected.authorized.post(
          pds.resolve('/xrpc/com.atproto.repo.uploadBlob'),
        )).statusCode,
        200,
      );
      expect(
        (await automated(client).onPds(
          pds,
          primary,
          linkedPds: null,
          askAccount: () => fail('unexpected prompt'),
        )).did,
        storage,
      );
      expect(approvals, 1);
      final session =
          await state.credentials.parent
                  .list()
                  .where((e) => e.path.contains('.build-'))
                  .single
              as File;
      expect(CredentialVault.isSealed(await session.readAsString()), isTrue);
      final backup = File('${state.credentials.path}.build-backup');
      await backup.writeAsString('backup');
      await builds.logout();
      expect(await backup.exists(), isTrue);
      expect(
        await state.credentials.readAsString(),
        'primary session sentinel',
      );
      final public = await builds.forRead(storage, primary);
      expect(await public!.read(buildCollection, 'preview'), isNull);
      expect(approvals, 1);
      expect((await builds.selectAccount(storage, primary)).did, storage);
      expect(approvals, 2);
    },
  );

  test(
    'migration preserves legacy drafts and identical releases from different repositories',
    () async {
      state.close();
      final legacy = sqlite3.open('${context.home}/state/test.sqlite');
      legacy.execute(
        'DROP TABLE previews; PRAGMA user_version=0; CREATE TABLE previews(owner TEXT, game TEXT, release TEXT, cid TEXT, previous TEXT, UNIQUE(owner,game,release))',
      );
      legacy.execute('INSERT INTO previews VALUES(?,?,?,?,?)', [
        owner,
        'game',
        'key',
        'cid',
        null,
      ]);
      legacy.dispose();
      state = await CliState.open(context);
      expect(
        state.db.select('SELECT build_did FROM previews').single['build_did'],
        owner,
      );
      state.db.execute(
        'INSERT OR REPLACE INTO previews(owner,game,release,cid,previous,build_did) VALUES(?,?,?,?,?,?)',
        [owner, 'game', 'key', 'cid', null, storage],
      );
      expect(
        state.db
            .select('SELECT build_did FROM previews ORDER BY rowid')
            .map((r) => r['build_did']),
        [owner, storage],
      );
    },
  );
}
