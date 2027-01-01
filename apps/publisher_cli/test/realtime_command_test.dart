import 'dart:convert';
import 'dart:io';

import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:devolve_credentials/devolve_credentials.dart';
import 'package:devolve_publisher_cli/src/auth.dart';
import 'package:devolve_publisher_cli/src/context.dart';
import 'package:devolve_publisher_cli/src/storage/cli_state.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:test/test.dart';

import 'cli_fixture.dart' show writeTestKey;

void main() {
  test(
    'CLI authorizes once and enables, lists, disables, and refreshes Managed Realtime grants',
    () async {
      final root = await Directory.systemTemp.createTemp('devolve-rt-cli-');
      addTearDown(() => root.delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final host = Uri.http('127.0.0.1:${server.port}');
      const owner = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
      const otherDid = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
      const game1 = '3k2a222222222';
      const game2 = '3k2a333333333';
      const game3 = '3k2a444444444';
      const game4 = '3k2a555555555';
      const maxFreeGames = 3;

      var approvals = 0;
      var activeSession = 'gs_first_token';
      var expireNext = false;
      final flows = <String, String>{};
      final grants = <String, Json>{};

      server.listen((request) async {
        final rawBody = await utf8.decodeStream(request);
        final response = request.response;
        void reply(Json json, {int status = 200}) {
          response.statusCode = status;
          response.headers.contentType = ContentType.json;
          response.write(jsonEncode(json));
        }

        final path = request.uri.path;
        if (path == '/auth/publisher/start' && request.method == 'GET') {
          expect(request.uri.queryParameters['handle'], owner);
          final handoff = request.uri.queryParameters['handoff'];
          expect(handoff, isNotEmpty);
          final flow = 'f' * 23 + '${++approvals}';
          flows[flow] = handoff!;
          activeSession = 'pub_${approvals.toString().padLeft(43, 'x')}';
          reply({
            'flow': flow,
            'authorizationUrl': host
                .resolve('/auth/continue?flow=$flow')
                .toString(),
          });
        } else if (path == '/auth/result' && request.method == 'GET') {
          final flow = request.uri.queryParameters['flow'];
          final expectedHandoff = flows[flow];
          final auth = request.headers.value(HttpHeaders.authorizationHeader);
          if (expectedHandoff != null &&
              auth != null &&
              auth.startsWith('Bearer ') &&
              hashSecret(auth.substring('Bearer '.length)) == expectedHandoff) {
            reply({'did': owner, 'expiresAt':DateTime.now().toUtc().add(const Duration(hours:1)).toIso8601String(), 'session': activeSession});
          } else {
            reply({'error': 'invalid_flow'}, status: 400);
          }
        } else if (path == '/v1/publisher/realtime') {
          final auth = request.headers.value(HttpHeaders.authorizationHeader);
          if (expireNext) {
            expireNext = false;
            reply({'error': 'expired'}, status: 401);
            await response.close();
            return;
          }
          if (auth != 'Bearer $activeSession') {
            reply({'error': 'unauthorized'}, status: 401);
            await response.close();
            return;
          }
          if (request.method == 'GET') {
            reply({
              'publisherDid': owner,
              'maxFreeGames': maxFreeGames,
              'grants': grants.values.toList(),
            });
          } else if (request.method == 'POST') {
            final data = object(jsonDecode(rawBody));
            final gameUri = data['gameUri'] as String;
            final enabled = data['enabled'] as bool;
            if (!gameUri.startsWith('at://$owner/')) {
              reply({
                'error': {
                  'code': 'forbidden',
                  'message': 'you can only manage realtime for your own games',
                },
              }, status: 403);
            } else {
              final existing = grants[gameUri];
              final alreadyEnabled = existing?['enabled'] == true;
              final currentEnabled = grants.values
                  .where((g) => g['enabled'] == true)
                  .length;
              if (enabled && !alreadyEnabled && currentEnabled >= maxFreeGames) {
                reply({
                  'error': {
                    'code': 'free_tier_limit_reached',
                    'message':
                        'Free tier supports up to $maxFreeGames enabled realtime games per publisher.',
                  },
                }, status: 429);
              } else {
                final row = {
                  'gameUri': gameUri,
                  'publisherDid': owner,
                  'tier': 'free',
                  'enabled': enabled,
                  'updatedAt': 1765800000 + grants.length,
                };
                grants[gameUri] = row;
                reply({'grant': row});
              }
            }
          } else {
            reply({'error': 'method_not_allowed'}, status: 405);
          }
        } else {
          reply({'error': 'unexpected', 'path': path}, status: 404);
        }
        await response.close();
      });

      final key = await writeTestKey(root, byte: 9);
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

      final binary = Platform.environment['DEVOLVE_TEST_BINARY'];
      final entrypoint = binary ?? '${root.path}/devolve.dill';
      if (binary == null) {
        final compile = await Process.run(Platform.resolvedExecutable, [
          'compile',
          'kernel',
          'bin/devolve.dart',
          '-o',
          entrypoint,
        ]);
        expect(
          compile.exitCode,
          0,
          reason: compile.stderr.toString() + compile.stdout.toString(),
        );
      }

      Future<Json> run(
        List<String> args, {
        bool nonInteractive = true,
        int exit = 0,
      }) async {
        final result = await Process.run(
          binary ?? Platform.resolvedExecutable,
          [
            if (binary == null) entrypoint,
            if (nonInteractive) '--non-interactive',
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

      // 1. Non-interactive call before browser consent stops with interaction_required.
      final unapproved = await run(['realtime', 'list'], exit: 1);
      expect(unapproved['code'], 'interaction_required');
      expect(approvals, 0);

      // 2. First interactive call completes AppView consent and enables game1.
      final firstEnable = await run([
        'realtime',
        'enable',
        game1,
      ], nonInteractive: false);
      expect(approvals, 1);
      expect(firstEnable['did'], owner);
      expect(firstEnable['gameRkey'], game1);
      expect(firstEnable['gameUri'], 'at://$owner/$catalogCollection/$game1');
      expect(firstEnable['enabled'], isTrue);
      expect(firstEnable['tier'], 'free');
      expect(firstEnable['updatedAt'], isA<String>());

      // Verify sealed hosted_session token was saved encrypted in SQLite.
      final checkState = await CliState.open(context);
      try {
        expect(CredentialVault.isSealed(checkState.settings.hostedSession!), isTrue);
      } finally {
        checkState.close();
      }

      // 3. Subsequent non-interactive calls reuse the sealed token (approvals stays 1).
      final secondEnable = await run(['realtime', 'enable', game2]);
      expect(secondEnable['enabled'], isTrue);
      final thirdEnable = await run([
        'realtime',
        'enable',
        'at://$owner/$catalogCollection/$game3',
      ]);
      expect(thirdEnable['gameRkey'], game3);
      expect(thirdEnable['enabled'], isTrue);
      expect(approvals, 1);

      final listed = await run(['realtime', 'list']);
      expect(listed['maxFreeGames'], maxFreeGames);
      expect(listed['enabledCount'], 3);
      expect((listed['grants'] as List), hasLength(3));
      expect(approvals, 1);

      // 4. Fourth enabled game hits the 3-game free-tier cap -> quota_exceeded.
      final fourth = await run(['realtime', 'enable', game4], exit: 1);
      expect(fourth['code'], 'quota_exceeded');
      expect(approvals, 1);

      // 5. Disable game2, then enable game4 in non-interactive mode.
      final disabled = await run(['realtime', 'disable', game2]);
      expect(disabled['gameRkey'], game2);
      expect(disabled['enabled'], isFalse);
      final fourthAfterDisable = await run(['realtime', 'enable', game4]);
      expect(fourthAfterDisable['gameRkey'], game4);
      expect(fourthAfterDisable['enabled'], isTrue);

      // 6. Another publisher's catalog AT URI fails with forbidden.
      final foreign = await run([
        'realtime',
        'enable',
        'at://$otherDid/$catalogCollection/$game1',
      ], exit: 1);
      expect(foreign['code'], 'forbidden');

      // 7. When AppView rejects an expired session with 401, interactive mode re-auths once.
      expireNext = true;
      final refreshed = await run(['realtime', 'list'], nonInteractive: false);
      expect(approvals, 2);
      expect(refreshed['enabledCount'], 3);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
