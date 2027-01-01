import 'dart:convert';
import 'dart:io';

import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:devolve_publisher_cli/src/auth.dart';
import 'package:devolve_publisher_cli/src/context.dart';
import 'package:devolve_publisher_cli/src/storage/cli_state.dart';
import 'package:devolve_credentials/devolve_credentials.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:test/test.dart';

import 'cli_fixture.dart' show writeTestKey;

void main() {
  test(
    'CLI verifies receipts, lists confirmed releases and conditionally restores a previous build',
    () async {
      final root = await Directory.systemTemp.createTemp('devolve-promote-');
      addTearDown(() => root.delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final host = Uri.http('127.0.0.1:${server.port}');
      const owner = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
      final records = <String, Json>{};
      final builds = <String, Json>{};
      var uploads = 0, updates = 0;
      var rejectSwap = false;
      String cid(String symbol) => 'bafyrei${symbol * 52}';
      var wrongImage = true;
      server.listen((request) async {
        final body = await request.fold<List<int>>(
          [],
          (b, chunk) => b..addAll(chunk),
        );
        final response = request.response;
        void reply(Json json) {
          response.headers.contentType = ContentType.json;
          response.write(jsonEncode(json));
        }

        final path = request.uri.path;
        if (path == '/.well-known/devolve-hosting') {
          reply({'service': 'devolve-game-cdn', 'services': []});
        } else if (path.endsWith('.getRecord')) {
          final query = request.uri.queryParameters;
          final row = query['collection'] == buildCollection
              ? builds[query['rkey']]
              : records[query['collection']];
          if (row == null) response.statusCode = 404;
          reply(row ?? {'error': 'RecordNotFound'});
        } else if (path.endsWith('.listRecords')) {
          final query = request.uri.queryParameters;
          expect(query['repo'], owner);
          expect(query['collection'], catalogCollection);
          expect(query['limit'], '50');
          final page = query['cursor'];
          if (page != null) expect(page, 'more/games');
          final row = records[catalogCollection]!;
          reply({
            'records': [
              if (page == null) row,
              {
                ...row,
                'uri':
                    'at://did:web:other.example.org/$catalogCollection/al5sejmco4lf3',
              },
            ],
            if (page == null) 'cursor': 'more/games',
          });
        } else if (path.endsWith('.uploadBlob')) {
          uploads++;
          final mime = request.headers.contentType!.mimeType;
          final submitted = wrongImage && mime == 'image/png'
              ? [0, 0, 0]
              : body;
          reply({
            'blob': HubImage(
              submitted,
              mimeType: mime,
            ).descriptor(fileCid(submitted)),
          });
        } else if (path.endsWith('.createRecord') ||
            path.endsWith('.putRecord')) {
          expect(request.headers.value('authorization'), 'DPoP local-mock');
          final data = object(jsonDecode(utf8.decode(body)));
          final collection = data['collection'] as String;
          final key = data['rkey'] as String;
          final update = path.endsWith('.putRecord');
          if (update) {
            expect(collection, catalogCollection);
            expect(data['swapRecord'], records[collection]!['cid']);
            if (rejectSwap) {
              response.statusCode = 400;
              reply({'error': 'InvalidSwap'});
              await response.close();
              return;
            }
            updates++;
          } else if (collection == buildCollection) {
            expect(builds.containsKey(key), isFalse);
          } else {
            expect(records.containsKey(collection), isFalse);
          }
          final row = {
            'uri': 'at://$owner/$collection/${data['rkey']}',
            'cid': collection == buildCollection
                ? cid(builds.isEmpty ? 'd' : 'e')
                : cid(['a', 'b', 'c'][updates]),
            'value': data['record'],
          };
          if (collection == buildCollection) {
            builds[key] = row;
          } else {
            records[collection] = row;
          }
          reply(row);
        } else {
          response.statusCode = 400;
          reply({'error': 'unexpected'});
        }
        await response.close();
      });

      final key = await writeTestKey(root, byte: 5);
      final origins = {
        'gateway': host.origin,
        'publisher': host.origin,
        'appview': host.origin,
      };
      final config = File.fromUri(root.uri.resolve('config.json'));
      await config.writeAsString(
        jsonEncode({'host': host.origin, 'origins': origins}),
      );
      final selected = (await Context.load(config.path))!;
      final context = Context(
        selected.name,
        root.path,
        selected.origins,
        host: host,
      );
      final state = await CliState.open(
        context,
        vault: CredentialVault(
          CliState.directory(context),
          'Devolve Publisher',
          keyFile: key,
        ),
      );
      final sessionFile = state.credentials;
      try {
        final store = SessionFile(sessionFile, state.vault);
        final pair = await const PointyCastleDPoPSigner().generateKeyPair();
        final legacy = OAuthSession(
          accessToken: 'local-mock',
          scope: scope,
          sub: owner,
          expiresAt: DateTime.now().add(const Duration(hours: 1)),
          issuer: host.origin,
          pds: host.origin,
          clientId: store.clientId,
          dpopPublicKey: pair.publicKey,
          dpopPrivateKey: pair.privateKey,
        );
        await store.set(owner, legacy);
      } finally {
        state.close();
      }

      Future<Json> run(List<String> args, {int exit = 0}) async {
        final binary = Platform.environment['DEVOLVE_TEST_BINARY'];
        final result = await Process.run(
          binary ?? Platform.resolvedExecutable,
          [
            if (binary == null) 'bin/devolve.dart',
            '--non-interactive',
            ...args,
            '--json',
          ],
          environment: {
            'DEVOLVE_CONFIG_DIR': root.path,
            'DEVOLVE_CREDENTIAL_KEY_FILE': key.path,
          },
        );
        expect(
          result.exitCode,
          exit,
          reason: result.stderr.toString() + result.stdout.toString(),
        );
        return object(jsonDecode(result.stdout as String));
      }

      final dist = await root.createTemp('web-');
      await File.fromUri(
        dist.uri.resolve('index.html'),
      ).writeAsString('<p>game</p>');
      await File.fromUri(dist.uri.resolve('icon.png')).writeAsBytes([1, 2, 3]);
      await File.fromUri(dist.uri.resolve('devolve.json')).writeAsString(
        jsonEncode({
          'format': 1,
          'name': 'Reviewed',
          'version': '1',
          'icon': 'icon.png',
        }),
      );
      final check = await run(['doctor', '--require-login']);
      expect(check['checks']['login']['status'], 'ok');
      expect(check['checks']['credentials']['status'], 'ok');
      expect(jsonEncode(check), isNot(contains('local-mock')));
      final preview = await run(['preview', dist.path]);
      expect(await sessionFile.readAsString(), isNot(contains('local-mock')));
      expect(preview['public'], true);
      final game = preview['gameRkey'] as String;
      final saved = await run(['preview', '--list', '--game', game]);
      expect(saved['drafts'].single['draftId'], preview['draftId']);
      expect(saved['drafts'].single['preview'], preview['preview']);
      final status = await run(['status', game]);
      expect(status['draftId'], preview['draftId']);
      expect(status['published'], isFalse);
      await dist.delete(recursive: true);
      final args = ['publish', preview['draftId'] as String, '--yes'];
      expect((await run(args, exit: 1))['error'], contains('blob descriptor'));
      expect(records.containsKey(catalogCollection), isFalse);
      wrongImage = false;
      final result = await run(args);
      expect(result['ref'], preview['ref']);
      final listing = records[catalogCollection]!['value'];
      expect(listing['name'], 'Reviewed');
      expect(listing['icon']['ref'][r'$link'], fileCid([1, 2, 3]));
      expect((await run(args))['uri'], result['uri']);
      final stale = await run([
        'unpublish',
        game,
        '--expect-cid',
        'bafyrei${'b' * 52}',
        '--yes',
      ], exit: 1);
      expect(stale['code'], 'conflict');
      expect(records[catalogCollection]!['value'], same(listing));

      final games = await run(['games']);
      expect(games['games'], hasLength(1));
      expect(games['games'][0]['gameRkey'], game);
      expect(games['games'][0]['release'], preview['release']);
      final next = await run([
        'games',
        '--cursor',
        games['nextCursor'] as String,
      ]);
      expect(next['games'], isEmpty);

      await dist.create();
      await File.fromUri(
        dist.uri.resolve('index.html'),
      ).writeAsString('new build');
      await File.fromUri(dist.uri.resolve('devolve.json')).writeAsString(
        jsonEncode({'format': 1, 'name': 'Updated', 'version': '2'}),
      );
      final nextPreview = await run(['preview', dist.path, '--game', game]);
      final beforePublish = await run(['releases', game]);
      expect(beforePublish['releases'], hasLength(1));
      expect(beforePublish['releases'][0]['release'], preview['release']);
      final refusal = await run([
        'publish',
        nextPreview['draftId'] as String,
        '--yes',
      ], exit: 1);
      expect(refusal['code'], 'confirmation_required');
      expect(refusal['error'], contains('name'));
      final second = await run([
        'publish',
        nextPreview['draftId'] as String,
        '--overwrite-listing',
        '--yes',
      ]);
      final rows = await run(['releases', game]);
      expect(rows['listingCid'], second['cid']);
      expect(rows['releases'], hasLength(2));
      expect(rows['releases'][0]['current'], true);
      expect(rows['releases'][1]['current'], false);
      expect(rows['releases'][1]['listingCid'], result['cid']);
      final oldRelease = preview['release'] as String;
      List<String> rollback(String expected) => [
        'rollback',
        game,
        '--to',
        oldRelease,
        '--expect-cid',
        expected,
        '--yes',
      ];
      final uploadCount = uploads;
      final staleRollback = await run(rollback(cid('a')), exit: 1);
      expect(staleRollback['code'], 'conflict');
      builds[oldRelease]!['cid'] = cid('z');
      expect((await run(rollback(cid('b')), exit: 1))['code'], 'conflict');
      builds[oldRelease]!['cid'] = preview['ref']['cid'];
      rejectSwap = true;
      expect((await run(rollback(cid('b')), exit: 1))['code'], 'conflict');
      expect(updates, 1);
      rejectSwap = false;
      final restored = await run(rollback(cid('b')));
      expect(restored['ref'], preview['ref']);
      expect(restored['previousCid'], second['cid']);
      final live = records[catalogCollection]!['value'];
      expect(live['build'], preview['ref']);
      expect(live['name'], 'Updated');
      expect(live['version'], '1');
      expect(live['playUrl'], listing['playUrl']);
      expect(live['icon'], listing['icon']);
      expect(uploads, uploadCount);
      expect(updates, 2);
      await sessionFile.delete();
      final signedOut = await run(['whoami'], exit: 1);
      expect(signedOut['code'], 'auth_required');
      final missing = await run(['doctor', '--require-login'], exit: 2);
      expect(missing['ok'], false);
      expect(missing['checks']['login']['status'], 'error');
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
