import 'dart:convert';
import 'dart:io';

import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:crypto/crypto.dart';
import 'package:devolve_publisher_cli/src/auth.dart';
import 'package:devolve_publisher_cli/src/commands/world.dart';
import 'package:devolve_publisher_cli/src/context.dart';
import 'package:devolve_publisher_cli/src/storage/cli_state.dart';
import 'package:devolve_credentials/devolve_credentials.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:devolve_worlds/devolve_worlds.dart';
import 'package:test/test.dart';

import 'cli_fixture.dart' show writeTestKey;

void main() {
  group('parseWorldDuration', () {
    test('parses simple and compound positive durations', () {
      expect(parseWorldDuration('45s'), const Duration(seconds: 45));
      expect(parseWorldDuration('30m'), const Duration(minutes: 30));
      expect(parseWorldDuration('24h'), const Duration(hours: 24));
      expect(parseWorldDuration('7d'), const Duration(days: 7));
      expect(
        parseWorldDuration('1d12h30m'),
        const Duration(days: 1, hours: 12, minutes: 30),
      );
    });

    test('rejects zero, negative, empty, and malformed durations', () {
      for (final bad in ['', '0h', '0s', '-5m', 'abc', '24x', '10']) {
        expect(
          () => parseWorldDuration(bad),
          throwsFormatException,
          reason: 'Expected "$bad" to fail',
        );
      }
    });
  });

  test(
    'CLI creates, lists, pauses, resumes, and deletes official Worlds',
    () async {
      final root = await Directory.systemTemp.createTemp('devolve-world-cli-');
      addTearDown(() => root.delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final host = Uri.http('127.0.0.1:${server.port}');
      const owner = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
      const gameId = 'al5sejmco4lf3';
      const otherGameId = 'al5sejmco4lf4';

      final worlds = <String, Json>{};
      var cidCounter = 0;
      var rejectNextSwap = false;
      String nextCid() {
        const alphabet = 'abcdefghijklmnopqrstuvwxyz234567';
        final symbol = alphabet[cidCounter++ % alphabet.length];
        return 'bafyrei${symbol * 52}';
      }

      // Seed a World for a different game to verify --game filtering.
      const otherRkey = 'other-game-world';
      worlds[otherRkey] = {
        'uri': 'at://$owner/$worldCollection/$otherRkey',
        'cid': nextCid(),
        'value': WorldRecordData(
          gameUri: 'at://$owner/$catalogCollection/$otherGameId',
          listed: true,
          hosting: WorldHosting.managed,
          capacity: 8,
          createdAt: DateTime.utc(2026, 1, 1),
          label: 'Other Game World',
          endpoint: 'ws://127.0.0.1:${server.port}/play/$owner/$otherRkey',
        ).toJson(),
      };

      server.listen((request) async {
        final body = await request.fold<List<int>>(
          [],
          (b, chunk) => b..addAll(chunk),
        );
        final response = request.response;
        void reply(Json json, {int status = 200}) {
          response.statusCode = status;
          response.headers.contentType = ContentType.json;
          response.write(jsonEncode(json));
        }

        final path = request.uri.path;
        if (path.endsWith('.getRecord')) {
          final q = request.uri.queryParameters;
          if (q['collection'] == worldCollection) {
            final row = worlds[q['rkey']];
            if (row == null) {
              reply({'error': 'RecordNotFound'}, status: 404);
            } else {
              reply(row);
            }
          } else {
            reply({'error': 'RecordNotFound'}, status: 404);
          }
        } else if (path.endsWith('.listRecords')) {
          final q = request.uri.queryParameters;
          expect(q['repo'], owner);
          expect(q['collection'], worldCollection);
          reply({'records': worlds.values.toList()});
        } else if (path.endsWith('.putRecord')) {
          expect(request.headers.value('authorization'), 'DPoP local-mock');
          final data = object(jsonDecode(utf8.decode(body)));
          expect(data['repo'], owner);
          expect(data['collection'], worldCollection);
          final rkey = data['rkey'] as String;
          final existing = worlds[rkey];
          if (data.containsKey('swapRecord')) {
            final swap = data['swapRecord'];
            if (rejectNextSwap) {
              rejectNextSwap = false;
              reply({'error': 'InvalidSwap'}, status: 400);
              await response.close();
              return;
            }
            if (swap == null && existing != null) {
              reply({'error': 'InvalidSwap'}, status: 400);
              await response.close();
              return;
            }
            if (swap != null && existing?['cid'] != swap) {
              reply({'error': 'InvalidSwap'}, status: 400);
              await response.close();
              return;
            }
          }
          final row = {
            'uri': 'at://$owner/$worldCollection/$rkey',
            'cid': nextCid(),
            'value': data['record'],
          };
          worlds[rkey] = row;
          reply({'uri': row['uri'], 'cid': row['cid']});
        } else if (path.endsWith('.deleteRecord')) {
          expect(request.headers.value('authorization'), 'DPoP local-mock');
          final data = object(jsonDecode(utf8.decode(body)));
          expect(data['repo'], owner);
          expect(data['collection'], worldCollection);
          final rkey = data['rkey'] as String;
          final existing = worlds[rkey];
          if (existing == null ||
              (data['swapRecord'] != null &&
                  existing['cid'] != data['swapRecord'])) {
            reply({'error': 'InvalidSwap'}, status: 400);
            await response.close();
            return;
          }
          worlds.remove(rkey);
          response.statusCode = 200;
        } else {
          reply({'error': 'unexpected'}, status: 400);
        }
        await response.close();
      });

      final key = await writeTestKey(root, byte: 9);
      final origins = {
        'gateway': host.origin,
        'publisher': host.origin,
        'appview': host.origin,
        'realtime': 'https://realtime.example.com',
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
      try {
        final store = SessionFile(state.credentials, state.vault);
        final pair = await const PointyCastleDPoPSigner().generateKeyPair();
        final session = OAuthSession(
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
        await store.set(owner, session);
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

      // 1. Create a permanent listed official World.
      final permanent = await run([
        'world',
        'create',
        '--game',
        gameId,
        '--label',
        'EU-West 1',
        '--capacity',
        '64',
        '--listed',
        '--config',
        '{"map":"courtyard"}',
      ]);
      final permRkey = permanent['rkey'] as String;
      expect(isTid(permRkey), isTrue);
      expect(permanent['gameUri'], 'at://$owner/$catalogCollection/$gameId');
      expect(permanent['label'], 'EU-West 1');
      expect(permanent['capacity'], 64);
      expect(permanent['listed'], isTrue);
      expect(permanent['config'], {'map': 'courtyard'});
      expect(permanent['hosting'], 'managed');
      expect(
        permanent['endpoint'],
        'wss://realtime.example.com/play/$owner/$permRkey',
      );
      expect(permanent['status'], 'active');
      expect(permanent.containsKey('expiresAt'), isFalse);
      final permPlayLink = Uri.parse(permanent['playLink'] as String);
      expect(permPlayLink.queryParameters['world'], '$owner/$permRkey');
      expect(permPlayLink.fragment, isEmpty);

      // Update label, capacity, and config in place via devolve world update.
      final updatedPerm = await run([
        'world',
        'update',
        permRkey,
        '--label',
        'EU-West Arena',
        '--capacity',
        '32',
        '--config',
        '{"map":"station","round":2}',
      ]);
      expect(updatedPerm['label'], 'EU-West Arena');
      expect(updatedPerm['capacity'], 32);
      expect(updatedPerm['config'], {'map': 'station', 'round': 2});

      // 2. Create a private invite-gated timed World.
      final inviteWorld = await run([
        'world',
        'create',
        '--game',
        gameId,
        '--capacity',
        '4',
        '--require-invite',
        '--expires-in',
        '24h',
      ]);
      final inviteRkey = inviteWorld['rkey'] as String;
      expect(inviteWorld['listed'], isFalse);
      expect(inviteWorld['capacity'], 4);
      expect(inviteWorld['expiresAt'], isA<String>());
      final inviteLink = Uri.parse(inviteWorld['playLink'] as String);
      expect(inviteLink.fragment, startsWith('invite='));
      final secret = inviteLink.fragment.substring('invite='.length);
      expect(secret.length, 43);
      final storedInviteRecord = object(worlds[inviteRkey]!['value']);
      expect(
        storedInviteRecord['inviteHash'],
        sha256.convert(utf8.encode(secret)).toString(),
      );

      // 3. List Worlds filtered by --game.
      final filtered = await run(['world', 'list', '--game', gameId]);
      final filteredList = (filtered['worlds'] as List).cast<Json>();
      expect(
        filteredList.map((w) => w['rkey']),
        unorderedEquals([permRkey, inviteRkey]),
      );

      // List all Worlds (includes the seeded World from otherGameId).
      final all = await run(['world', 'list']);
      expect((all['worlds'] as List), hasLength(3));
      final otherPaused = await run(['world', 'pause', otherRkey]);
      expect(otherPaused['status'], 'paused');

      // 4. Pause a World and verify swap conflict mapping.
      rejectNextSwap = true;
      final conflict = await run(['world', 'pause', inviteRkey], exit: 1);
      expect(conflict['code'], 'conflict');

      final paused = await run(['world', 'pause', inviteRkey]);
      expect(paused['status'], 'paused');
      expect(object(worlds[inviteRkey]!['value'])['status'], 'paused');

      // 5. Resume and clear expiry to make the World permanent.
      final resumed = await run([
        'world',
        'resume',
        inviteRkey,
        '--clear-expiry',
      ]);
      expect(resumed['status'], 'active');
      expect(resumed.containsKey('expiresAt'), isFalse);
      expect(
        object(worlds[inviteRkey]!['value']).containsKey('expiresAt'),
        isFalse,
      );

      // 6. Resume with a new --expires-in deadline.
      final timed = await run([
        'world',
        'resume',
        inviteRkey,
        '--expires-in',
        '7d',
      ]);
      expect(timed['status'], 'active');
      final nextExpiry = DateTime.parse(timed['expiresAt'] as String);
      expect(
        nextExpiry.difference(DateTime.now().toUtc()).inDays,
        greaterThanOrEqualTo(6),
      );

      // 7. Delete the World and verify it's removed.
      final deleted = await run(['world', 'delete', inviteRkey]);
      expect(deleted['deleted'], isTrue);
      expect(worlds.containsKey(inviteRkey), isFalse);

      final afterDelete = await run(['world', 'list', '--game', gameId]);
      expect((afterDelete['worlds'] as List).map((w) => w['rkey']), [permRkey]);

      final missingDelete = await run(['world', 'delete', inviteRkey], exit: 1);
      expect(missingDelete['code'], 'not_found');
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
