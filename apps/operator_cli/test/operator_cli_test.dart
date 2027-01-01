import 'dart:convert';
import 'dart:io';

import 'package:devolve_credentials/devolve_credentials.dart';
import 'package:devolve_operator_cli/devolve_operator_cli.dart' as cli;
import 'package:devolve_operator_cli/src/admin.dart';
import 'package:devolve_operator_cli/src/operator_context.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  test(
    'worker HTTP commands require an explicit target and valid arguments',
    () async {
      for (final args in [
        ['pause', '--reason', 'cost'],
        ['pause', '--global', '--game', 'global', '--reason', 'incident'],
        ['pause', '--global', '--reason', 'other'],
        ['resume', '--global'],
        ['status', '--game', 'global'],
        ['audit', '--global', '--limit', '101'],
      ]) {
        final errors = StringBuffer();
        expect(await cli.run(['http', ...args], err: errors), 1);
        expect(errors.toString(), isNot(contains('--context')));
      }
    },
  );
  group('OperatorContext', () {
    test(
      'requires an explicit --context and never falls back to defaultContext',
      () async {
        final dir = await Directory.systemTemp.createTemp('devolve-op-test-');
        addTearDown(() => dir.delete(recursive: true));
        final configFile = File(path.join(dir.path, 'operator.json'));
        await configFile.writeAsString(
          jsonEncode({
            'defaultContext': 'prod',
            'contexts': {
              'prod': {'gateway': 'https://cdn.example.com'},
            },
          }),
        );
        if (!Platform.isWindows) {
          await Process.run('chmod', ['600', configFile.path]);
        }

        await expectLater(
          OperatorContext.load(null, configFile.path),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('--context'),
            ),
          ),
        );
      },
    );

    test('rejects group/world-readable operator.json on POSIX', () async {
      if (Platform.isWindows) return;
      final dir = await Directory.systemTemp.createTemp('devolve-op-perm-');
      addTearDown(() => dir.delete(recursive: true));
      final configFile = File(path.join(dir.path, 'operator.json'));
      await configFile.writeAsString(
        jsonEncode({
          'contexts': {
            'prod': {'gateway': 'https://cdn.example.com'},
          },
        }),
      );
      await Process.run('chmod', ['644', configFile.path]);

      await expectLater(
        OperatorContext.load('prod', configFile.path),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('chmod 600'),
          ),
        ),
      );

      await Process.run('chmod', ['600', configFile.path]);
      final ctx = await OperatorContext.load('prod', configFile.path);
      expect(ctx.name, 'prod');
      expect(ctx.gateway.origin, 'https://cdn.example.com');
    });
  });

  group('Admin', () {
    late Directory dir;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('operator-auth-');
      addTearDown(() => dir.delete(recursive: true));
    });

    OperatorContext context([String node = 'https://api.example.com']) =>
        OperatorContext(
          'prod',
          {
            'gateway': Uri.parse('https://cdn.example.com'),
            'node': Uri.parse(node),
          },
          const {},
          stateDirectory: Directory(path.join(dir.path, 'sessions')),
        );

    test('privileged commands require login before sending requests', () async {
      final admin = Admin(
        context(),
        MockClient((_) async => fail('unexpected request')),
      );
      await expectLater(
        admin.moderationList(),
        throwsA(
          isA<PublishingException>().having(
            (e) => e.message,
            'message',
            contains('devolve-operator login'),
          ),
        ),
      );
    });

    test(
      'loopback login, context isolation, authenticated commands and logout',
      () async {
        final token = 'op_${'b' * 43}';
        final flow = 'a' * 24;
        final code = 'c' * 43;
        final expiresAt = DateTime.now()
            .toUtc()
            .add(const Duration(hours: 1))
            .toIso8601String();
        final node = context().origins['node']!;
        late Uri callback;
        late String challenge;
        final authenticated = <String>[];
        final client = MockClient((request) async {
          final uri = request.url;
          expect(uri.origin, node.origin);
          if (uri.path == '/auth/operator/start') {
            expect(uri.queryParameters['handle'], 'alice.test');
            challenge = uri.queryParameters['handoff']!;
            callback = Uri.parse(
              'http://127.0.0.1:${uri.queryParameters['port']}/oauth/callback',
            );
            return http.Response(
              jsonEncode({
                'authorizationUrl': '$node/auth/continue?flow=$flow',
                'flow': flow,
              }),
              200,
            );
          }
          if (uri.path == '/auth/result') {
            expect(request.headers['X-Devolve-Operator-Code'], code);
            expect(
              hashSecret(request.headers['authorization']!.substring(7)),
              challenge,
            );
            return http.Response(
              jsonEncode({
                'did': 'did:plc:alice',
                'session': token,
                'expiresAt': expiresAt,
              }),
              200,
            );
          }
          expect(request.headers['authorization'], 'Bearer $token');
          expect(request.followRedirects, false);
          authenticated.add('${request.method} ${uri.path}');
          return http.Response('{}', 200);
        });
        final key = File.fromUri(dir.uri.resolve('test.key'));
        await key.writeAsBytes(List.filled(32, 7));
        if (!Platform.isWindows) await Process.run('chmod', ['600', key.path]);
        final vault = CredentialVault(dir, 'operator-test', keyFile: key);
        final admin = Admin(context(), client, vault: vault);
        final result = await admin.auth.login('alice.test', (uri) async {
          expect(uri.toString(), '$node/auth/continue?flow=$flow');
          Future<http.Response> redirect(String state) => http.get(
            callback.replace(
              queryParameters: {
                'state': state,
                'iss': node.origin,
                'code': code,
              },
            ),
          );
          expect((await redirect('wrong')).statusCode, 400);
          expect((await redirect(flow)).statusCode, 200);
        });
        expect(result, {'did': 'did:plc:alice', 'expiresAt': expiresAt});
        final db = sqlite3.open(
          path.join(context().stateDirectory.path, 'sessions.sqlite'),
        );
        addTearDown(db.dispose);
        String saved() =>
            db.select('SELECT token FROM sessions').single['token'] as String;
        expect(CredentialVault.isSealed(saved()), isTrue);
        expect(saved(), isNot(contains(token)));
        final reopened = Admin(context(), client, vault: vault);
        await reopened.moderationBlock(kind: 'did', target: 'did:plc:abc');
        expect(CredentialVault.isSealed(saved()), isTrue);
        await reopened.workerHttp({'action': 'status', 'target': 'global'});
        await reopened.didWebAllow('did:web:studio.example.com');
        await expectLater(
          Admin(context('https://other.example'), client).moderationList(),
          throwsA(isA<PublishingException>()),
        );
        final sealed = saved();
        await reopened.auth.logout();
        await expectLater(
          admin.moderationList(),
          throwsA(isA<PublishingException>()),
        );
        expect(authenticated, [
          'POST /operator/moderation',
          'POST /operator/worker-http',
          'POST /operator/moderation',
          'DELETE /operator/session',
        ]);

        final failing = Admin(
          context(),
          MockClient((request) async {
            expect(request.method, 'DELETE');
            expect(request.headers['authorization'], 'Bearer $token');
            return http.Response('{}', 503);
          }),
          vault: vault,
        );
        db.execute('INSERT INTO sessions VALUES (?, ?, ?, ?)', [
          context().name,
          node.origin,
          sealed,
          expiresAt,
        ]);
        await expectLater(
          failing.auth.logout(),
          throwsA(
            isA<PublishingException>().having(
              (e) => e.message,
              'message',
              contains('Local session cleared'),
            ),
          ),
        );
        expect(db.select('SELECT * FROM sessions'), isEmpty);
        await expectLater(
          admin.auth.currentToken(),
          throwsA(isA<PublishingException>()),
        );
      },
    );

    test(
      'backups checks node, gateway, and pds (no worker database)',
      () async {
        final context = OperatorContext(
          'prod',
          {'gateway': Uri.parse('https://cdn.example.com')},
          const {},
          stateDirectory: dir,
        );
        final client = MockClient((_) async => http.Response('{}', 200));
        final report = await Admin(context, client).backups();
        final backups = report['backups'] as Map<String, dynamic>;
        expect(backups.keys, unorderedEquals(['node', 'gateway', 'pds']));
      },
    );

    test('health checks GET /health on executor and gateway hosting', () async {
      final context = OperatorContext(
        'prod',
        {
          'gateway': Uri.parse('https://cdn.example.com'),
          'publisher': Uri.parse('https://publish.example.com'),
          'executor': Uri.parse('https://play.example.com'),
        },
        const {},
        stateDirectory: dir,
      );
      final requested = <Uri>[];
      final client = MockClient((request) async {
        requested.add(request.url);
        if (request.url.path == '/.well-known/devolve-hosting') {
          return http.Response(
            jsonEncode({
              'service': 'devolve-game-cdn',
              'version': 1,
              'services': ['stateless-worker', 'stateful-worker'],
            }),
            200,
          );
        }
        if (request.url.path == '/health') {
          return http.Response(
            jsonEncode({'status': 'ok', 'requirePlayTicket': true}),
            200,
          );
        }
        return http.Response('Not found', 404);
      });
      final report = await Admin(context, client).health();
      expect(report['ok'], isTrue);
      expect(report.containsKey('warnings'), isFalse);
      expect(
        requested.map((u) => u.toString()),
        containsAll([
          'https://cdn.example.com/.well-known/devolve-hosting',
          'https://play.example.com/health',
        ]),
      );
    });

    test(
      'CLI prints a warning to stderr when executor has requirePlayTicket=false',
      () async {
        final dir = await Directory.systemTemp.createTemp('devolve-op-warn-');
        addTearDown(() => dir.delete(recursive: true));
        final configFile = File(path.join(dir.path, 'operator.json'));
        await configFile.writeAsString(
          jsonEncode({
            'contexts': {
              'prod': {
                'gateway': 'https://cdn.example.com',
                'executor': 'https://play.example.com',
              },
            },
          }),
        );
        if (!Platform.isWindows) {
          await Process.run('chmod', ['600', configFile.path]);
        }

        final client = MockClient((request) async {
          if (request.url.path == '/.well-known/devolve-hosting') {
            return http.Response(
              jsonEncode({
                'service': 'devolve-game-cdn',
                'version': 1,
                'services': ['stateless-worker', 'stateful-worker'],
              }),
              200,
            );
          }
          if (request.url.path == '/health') {
            return http.Response(
              jsonEncode({'status': 'ok', 'requirePlayTicket': false}),
              200,
            );
          }
          return http.Response('Not found', 404);
        });

        final outBuf = StringBuffer();
        final errBuf = StringBuffer();
        final exitCode = await cli.run(
          [
            'health',
            '--context',
            'prod',
            '--config',
            configFile.path,
            '--json',
          ],
          httpClient: client,
          out: outBuf,
          err: errBuf,
        );

        expect(exitCode, 0);
        expect(errBuf.toString(), contains('WARNING:'));
        expect(errBuf.toString(), contains('requirePlayTicket=false'));
        final parsed = jsonDecode(outBuf.toString()) as Map<String, dynamic>;
        expect(parsed['warnings'], isA<List>());
        expect(
          (parsed['warnings'] as List).single,
          contains('requirePlayTicket=false'),
        );
      },
    );
  });
}
