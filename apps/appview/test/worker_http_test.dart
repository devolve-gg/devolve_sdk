import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:devolve_node/devolve_node.dart';
import 'package:devolve_node/src/worker_http_service.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  const did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
  const game = '3k2a222222222', scope = 'g/$did/$game';
  final rule = {
    'moduleCid': fileCid(utf8.encode('approved-module')),
    'world': {
      'callers': ['player'],
      'capacity': 4,
      'tickHz': 0,
    },
    ...workerHttpRule({
      'module': 'chat.wasm',
      'method': 'POST',
      'url': 'https://api.example.com/v1/chat',
      'auth': {'header': 'Authorization', 'scheme': 'Bearer', 'secret': 'chat'},
      'responsePath': '/messages/0/text',
    }),
  };
  test(
    'worker HTTP assignment requires unique tokens and exact game scopes',
    () {
      const workers = {'host': 'worker-proof', 'other': 'second-proof'};
      expect(parseWorkerHttpScopes(null, workers), isEmpty);
      for (final raw in [
        '{"host":["*"]}',
        '{"host":["g/$did/*"]}',
        '{"unknown":["$scope"]}',
        '[]',
      ]) {
        expect(
          () => parseWorkerHttpScopes(raw, workers),
          throwsFormatException,
        );
      }
      expect(
        () => parseWorkerHttpScopes('{"host":["$scope"]}', {
          'host': 'same',
          'other': 'same',
        }),
        throwsFormatException,
      );
    },
  );
  test(
    'worker and publisher authority routes require distinct credentials',
    () async {
      final store = AuthorityStore.open(':memory:');
      addTearDown(store.close);
      store.db.execute('INSERT INTO game_authorities VALUES (?,?,?)', [
        scope,
        did,
        'today',
      ]);
      final broker = WorkerHttpService(
        store,
        CredentialCipher.testKey(),
        (_, _) async => [rule],
        client: () => MockClient((req) async {
          expect(req.headers['authorization'], 'Bearer credential');
          return http.Response(
            '{"messages":[{"text":"ok","other":"private"}],"private":"hidden"}',
            200,
          );
        }),
      );
      final api = WorkerInternalApi.withAuthorities(
        authorities: GameAuthorityAccounts(
          store: store,
          checkPolicy: (_, _) async {},
        ),
        writer: null,
        workerHttp: broker,
        publisherToken: 'publisher-proof',
        operatorToken: 'operator-proof',
        workerTokens: const {'host': 'worker-proof', 'other': 'second-proof'},
        httpScopes: parseWorkerHttpScopes('{"host":["$scope"]}', const {
          'host': 'worker-proof',
          'other': 'second-proof',
        }),
      );
      final server = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        if (!await api.handle(request)) {
          request.response.statusCode = 404;
          await request.response.close();
        }
      });
      final origin = Uri.parse('http://127.0.0.1:${server.port}');
      Future<http.Response> post(String path, String token, Json body) =>
          http.post(
            origin.resolve(path),
            headers: {'authorization': 'Bearer $token'},
            body: jsonEncode(body),
          );
      const manage = '/internal/publisher/secret',
          dispatch = '/internal/worker/http';
      final set = {
        'publisher': did,
        'game': game,
        'name': 'chat',
        'action': 'set',
        'approval': hashJson([rule]),
        'value': 'credential',
      };
      final call = {'scope': scope, 'grant': hashJson(rule), 'body': '{}'};
      expect((await post(manage, 'worker-proof', set)).statusCode, 401);
      expect((await post(dispatch, 'publisher-proof', call)).statusCode, 401);
      expect((await post(manage, 'publisher-proof', set)).statusCode, 200);
      expect((await post(dispatch, 'second-proof', call)).statusCode, 403);
      expect(
        (await post(dispatch, 'worker-proof', {
          ...call,
          'scope': 'g/$did/3k2a333333333',
        })).statusCode,
        403,
      );
      expect(store.db.select('SELECT * FROM worker_http_usage'), isEmpty);
      final result = await post(dispatch, 'worker-proof', call);
      expect(result.statusCode, 200);
      const path = '/internal/operator/worker-http';
      final pause = {
        'actor': did,
        'action': 'pause',
        'target': 'global',
        'reason': 'incident',
      };
      for (final token in ['worker-proof', 'publisher-proof']) {
        expect((await post(path, token, pause)).statusCode, 401);
      }
      expect((await post(manage, 'operator-proof', set)).statusCode, 401);
      expect((await post(dispatch, 'operator-proof', call)).statusCode, 401);
      final state = await post(path, 'operator-proof', pause);
      expect(state.statusCode, 200);
      expect(jsonDecode(state.body)['effectivePaused'], true);
      expect((await post(dispatch, 'worker-proof', call)).statusCode, 403);
      expect(
        (await post(manage, 'publisher-proof', {
          'publisher': did,
          'game': game,
          'action': 'list',
        })).statusCode,
        200,
      );
      expect(
        store.db.select('SELECT calls FROM worker_http_usage').single['calls'],
        1,
      );
      expect(jsonDecode(result.body), {
        'status': 200,
        'body': base64Encode(utf8.encode('"ok"')),
      });
    },
  );
  test(
    'secret custody binds scopes and approvals, injects once and supports revocation',
    () async {
      final store = AuthorityStore.open(':memory:');
      addTearDown(store.close);
      var calls = 0;
      final broker = WorkerHttpService(
        store,
        CredentialCipher.testKey(),
        (_, _) async => [rule],
        client: () => MockClient((req) async {
          calls++;
          expect(req.method, 'POST');
          expect(req.url.toString(), rule['url']);
          expect(req.headers['authorization'], 'Bearer api-secret');
          expect(req.followRedirects, false);
          expect(req.body, '{}');
          return http.Response(
            'redirect',
            307,
            headers: {'location': 'https://elsewhere.example/'},
          );
        }),
      );
      final set = {
        'game': game,
        'name': 'chat',
        'action': 'set',
        'approval': hashJson([rule]),
        'value': 'api-secret',
      };
      await expectLater(
        broker.manage(did, {...set, 'approval': 'wrong'}),
        throwsA(isA<GameAuthorityException>()),
      );
      await broker.manage(did, set);
      final row = store.db.select('SELECT sealed FROM worker_secrets').single;
      expect(row['sealed'], startsWith('v1.'));
      expect(row['sealed'], isNot(contains('api-secret')));
      final list = await broker.manage(did, {'action': 'list', 'game': game});
      expect(list['secrets'].single['name'], 'chat');
      expect(jsonEncode(list), isNot(contains('api-secret')));
      final input = {'grant': hashJson(rule), 'body': '{}'};
      expect(await broker.dispatch(scope, input), {'status': 307, 'body': ''});
      await expectLater(
        broker.dispatch('g/$did/3k2a333333333', input),
        throwsA(isA<GameAuthorityException>()),
      );
      for (final change in [
        {'url': 'https://api.example.com/v2/chat'},
        {'method': 'PUT'},
        {'module': 'other.wasm'},
      ]) {
        await expectLater(
          broker.dispatch(scope, {
            'grant': hashJson({...rule, ...change}),
          }),
          throwsA(isA<GameAuthorityException>()),
        );
      }
      await broker.manage(did, {
        'game': game,
        'action': 'remove',
        'name': 'chat',
      });
      await expectLater(
        broker.dispatch(scope, input),
        throwsA(isA<GameAuthorityException>()),
      );
      expect(calls, 1);
    },
  );

  test(
    'game-wide quota and bounded replies also apply to public calls',
    () async {
      final store = AuthorityStore.open(':memory:');
      addTearDown(store.close);
      var calls = 0;
      final public = {...rule, 'method': 'GET'}..remove('auth');
      final broker = WorkerHttpService(
        store,
        CredentialCipher.testKey(),
        (_, _) async => [public],
        client: () => MockClient((req) async {
          calls++;
          expect(req.headers.containsKey('authorization'), false);
          return http.Response('x' * 8193, 200);
        }),
      );
      final input = {'grant': hashJson(public)};
      final minute = DateTime.now().millisecondsSinceEpoch ~/ 60000;
      store.db.execute('INSERT INTO worker_http_usage VALUES(?,?,?)', [
        scope,
        minute,
        59,
      ]);
      await expectLater(
        broker.dispatch(scope, input),
        throwsA(
          isA<GameAuthorityException>().having((e) => e.status, 'status', 502),
        ),
      );
      await expectLater(
        broker.dispatch(scope, input),
        throwsA(
          isA<GameAuthorityException>().having((e) => e.status, 'status', 429),
        ),
      );
      expect(calls, 1);
    },
  );

  final set = {
    'game': game,
    'name': 'chat',
    'action': 'set',
    'approval': hashJson([rule]),
    'value': 'key-example-789',
  };
  final call = {'grant': hashJson(rule), 'body': '{}'};
  final denied = throwsA(isA<GameAuthorityException>());

  const target = 'at://$did/$catalogCollection/$game';
  const pause = {'action': 'pause', 'target': target, 'reason': 'incident'};
  const resume = {'action': 'resume', 'target': target, 'revision': 1};
  const audit = {'action': 'audit', 'target': target};
  final public =
      {
          ...rule,
          'url': 'https://api.example.com/private-path?access=PRIVATE_QUERY',
        }
        ..remove('responsePath')
        ..remove('auth');
  final publicCall = {'grant': hashJson(public), 'body': 'PRIVATE_BODY'};

  test(
    'game pause isolates public and authenticated HTTP without consuming quota',
    () async {
      final store = AuthorityStore.open(':memory:');
      addTearDown(store.close);
      var sends = 0;
      final service = WorkerHttpService(
        store,
        CredentialCipher.testKey(),
        (_, _) async => [rule, public],
        client: () => MockClient((_) async {
          sends++;
          return http.Response(
            '{"messages":[{"text":"PRIVATE_RESPONSE"}]}',
            200,
          );
        }),
      );
      final command = service.controls.command;
      await service.manage(did, set);
      await service.dispatch(scope, call, worker: 'east');
      await service.dispatch(scope, publicCall, worker: 'east');
      expect(command(did, pause)['effectivePaused'], true);
      expect(command(did, pause)['game']['revision'], 1);
      for (final request in [call, publicCall]) {
        await expectLater(
          service.dispatch(
            scope,
            request,
            worker: 'east',
            lookup: (_) => fail('paused lookup'),
          ),
          denied,
        );
      }
      expect(
        store.db.select('SELECT calls FROM worker_http_usage').single['calls'],
        2,
      );
      await service.dispatch('g/$did/3k2a333333333', publicCall);
      expect(sends, 3);
      command(did, {...pause, 'target': 'global'});
      await expectLater(
        service.dispatch('g/$did/3k2a333333333', publicCall),
        denied,
      );
      expect(
        () => command(did, {...resume, 'target': 'global', 'revision': 0}),
        throwsA(
          isA<GameAuthorityException>().having((e) => e.status, 'status', 409),
        ),
      );
      expect(command(did, {...resume, 'target': 'global'})['pausedGames'], 1);
      await expectLater(service.dispatch(scope, call), denied);
      expect(command(did, resume)['effectivePaused'], false);
      await service.dispatch(scope, publicCall);
      final page = command(did, {...audit, 'limit': 2});
      final next = command(did, {...audit, 'before': page['nextBefore']});
      expect(next['events'].first['id'], lessThan(page['events'].last['id']));
      final events = command(did, audit)['events'] as List;
      expect(events.where((e) => e['kind'] == 'attempt'), hasLength(3));
      expect(events.where((e) => e['kind'] == 'control'), hasLength(4));
      final text = jsonEncode(events);
      expect(text, contains('api.example.com'));
      expect(text, contains(rule['moduleCid']));
      for (final value in [
        'PRIVATE_',
        'private-path',
        'key-example-789',
        'authorization',
        '3k2a333333333',
      ]) {
        expect(text, isNot(contains(value)));
      }
    },
  );

  test(
    'pause and rapid resume invalidate lookups and suppress replies for both kinds of HTTP',
    () async {
      for (final request in [call, publicCall]) {
        final store = AuthorityStore.open(':memory:');
        addTearDown(store.close);
        final grants = Completer<List<Json>>(),
            provider = Completer<http.Response>(),
            started = Completer<void>();
        var reads = 0;
        final service = WorkerHttpService(
          store,
          CredentialCipher.testKey(),
          (_, _) async => ++reads == 2 ? grants.future : [rule, public],
          client: () => MockClient((_) async {
            started.complete();
            return provider.future;
          }),
        );
        await service.manage(did, set);
        final resolving = service.dispatch(scope, request);
        service.controls.command(did, pause);
        service.controls.command(did, resume);
        grants.complete([rule, public]);
        await expectLater(resolving, denied);
        expect(started.isCompleted, false);
        final sending = service.dispatch(scope, request);
        await started.future;
        expect(service.controls.command(did, pause)['outstanding'], 1);
        service.controls.command(did, {...resume, 'revision': 3});
        provider.complete(http.Response('{"messages":[{"text":"ok"}]}', 200));
        await expectLater(sending, denied);
        final events = service.controls.command(did, audit)['events'] as List;
        expect(
          events.singleWhere((e) => e['kind'] == 'attempt')['outcome'],
          'cancelled',
        );
      }
    },
  );

  test(
    'pause and history survive restart, abandoned calls stay unknown and denials aggregate',
    () async {
      final dir = await Directory.systemTemp.createTemp('http-control');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}/authority.db';
      final first = AuthorityStore.open(path);
      final controls = WorkerHttpService(
        first,
        CredentialCipher.testKey(),
        (_, _) async => [],
      ).controls;
      controls.command(did, pause);
      first.db.execute(
        "INSERT INTO worker_http_audit(scope,timestamp,kind,outcome,details) VALUES(?,?,'attempt','pending','{}')",
        [scope, DateTime.now().millisecondsSinceEpoch],
      );
      first.close();
      final second = AuthorityStore.open(path);
      addTearDown(second.close);
      final service = WorkerHttpService(
        second,
        CredentialCipher.testKey(),
        (_, _) async => fail('paused'),
      );
      for (var i = 0; i < 20; i++) {
        await expectLater(service.dispatch(scope, call), denied);
      }
      final events = service.controls.command(did, audit)['events'] as List;
      expect(
        events.where((e) => e['outcome'] == 'outcome_unknown'),
        hasLength(1),
      );
      expect(
        events
            .where((e) => e['outcome'] == 'http_paused')
            .fold<int>(0, (n, e) => n + (e['count'] as int)),
        20,
      );
      expect(service.controls.command(did, resume)['game']['revision'], 2);
    },
  );

  test(
    'failure to persist a pause stops both kinds of HTTP until recovery',
    () async {
      final store = AuthorityStore.open(':memory:');
      addTearDown(store.close);
      final broker = WorkerHttpService(
        store,
        CredentialCipher.testKey(),
        (_, _) async => fail('no lookup'),
      );
      store.db.execute(
        "CREATE TRIGGER full BEFORE INSERT ON worker_http_audit BEGIN SELECT RAISE(ABORT, 'storage full'); END",
      );
      expect(() => broker.controls.command(did, pause), denied);
      expect(store.db.select('SELECT * FROM worker_http_switch'), isEmpty);
      for (final request in [call, publicCall]) {
        await expectLater(broker.dispatch(scope, request), denied);
      }
    },
  );

  test(
    'failed finalization suppresses replies and leaves a pending receipt',
    () async {
      final store = AuthorityStore.open(':memory:');
      addTearDown(store.close);
      var sent = 0;
      final broker = WorkerHttpService(
        store,
        CredentialCipher.testKey(),
        (_, _) async => [public],
        client: () => MockClient((_) async {
          sent++;
          return http.Response('never delivered', 200);
        }),
      );
      store.db.execute(
        "CREATE TRIGGER full BEFORE UPDATE ON worker_http_audit BEGIN SELECT RAISE(ABORT, 'storage full'); END",
      );
      await expectLater(broker.dispatch(scope, publicCall), denied);
      await expectLater(broker.dispatch(scope, publicCall), denied);
      expect(sent, 1);
      expect(
        store.db
            .select('SELECT outcome FROM worker_http_audit')
            .single['outcome'],
        'pending',
      );
    },
  );

  test('audit failures roll back debits and suspend outbound HTTP', () async {
    final store = AuthorityStore.open(':memory:');
    addTearDown(store.close);
    final broker = WorkerHttpService(
      store,
      CredentialCipher.testKey(),
      (_, _) async => [rule],
      client: () => MockClient((_) async => fail('must never send')),
    );
    await broker.manage(did, set);
    store.db.execute(
      "CREATE TRIGGER full BEFORE INSERT ON worker_http_audit BEGIN SELECT RAISE(ABORT, 'storage full'); END",
    );
    await expectLater(broker.dispatch(scope, call), denied);
    expect(store.db.select('SELECT * FROM worker_secret_usage'), isEmpty);
    store.db.execute('DROP TRIGGER full');
    expect(
      broker.controls.command(did, {
        'action': 'status',
        'target': 'global',
      })['storageHalted'],
      true,
    );
    await expectLater(broker.dispatch(scope, call), denied);
  });

  test(
    'only an approved CID and room policy from the current release can use a secret',
    () async {
      final store = AuthorityStore.open(':memory:');
      addTearDown(store.close);
      var active = [rule];
      var requests = 0;
      final service = WorkerHttpService(
        store,
        CredentialCipher.testKey(),
        (_, _) async => active,
        client: () => MockClient((req) async {
          requests++;
          return http.Response('ok', 200);
        }),
      );
      await service.manage(did, set);
      for (final replacement in [
        {...rule, 'moduleCid': fileCid(utf8.encode('replacement-module'))},
        {
          ...rule,
          'world': {
            'callers': ['guest'],
            'capacity': 4,
            'tickHz': 0,
          },
        },
        {...rule, 'url': 'https://other.example.org/'},
        {...rule, 'responsePath': '/private'},
      ]) {
        active = [replacement];
        await expectLater(service.dispatch(scope, call), denied);
        await expectLater(
          service.dispatch(scope, {'grant': hashJson(replacement)}),
          denied,
        );
      }
      active = [];
      await expectLater(service.dispatch(scope, call), denied);
      await expectLater(
        service.dispatch(scope, {'rule': rule}),
        throwsFormatException,
      );
      expect(requests, 0);
    },
  );

  test(
    'revocation wins over pending updates and in-flight responses',
    () async {
      final store = AuthorityStore.open(':memory:');
      addTearDown(store.close);
      final pending = Completer<List<Json>>();
      final provider = Completer<http.Response>();
      final started = Completer<void>();
      var reads = 0;
      final service = WorkerHttpService(
        store,
        CredentialCipher.testKey(),
        (_, _) async => ++reads == 3 ? pending.future : [rule],
        client: () => MockClient((req) async {
          started.complete();
          return provider.future;
        }),
      );
      await service.manage(did, set);
      final result = service.dispatch(scope, call);
      await started.future;
      final rotation = service.manage(did, set);
      await service.manage(did, {
        'game': game,
        'name': 'chat',
        'action': 'remove',
      });
      pending.complete([rule]);
      await expectLater(rotation, denied);
      provider.complete(http.Response('sensitive', 200));
      await expectLater(result, denied);
      expect(store.db.select('SELECT name FROM worker_secrets'), isEmpty);
    },
  );

  test(
    'provider errors and accidental credential echoes are withheld',
    () async {
      final store = AuthorityStore.open(':memory:');
      addTearDown(store.close);
      late http.Response reply;
      final service = WorkerHttpService(
        store,
        CredentialCipher.testKey(),
        (_, _) async => [rule],
        client: () => MockClient((req) async => reply),
      );
      await service.manage(did, set);
      for (final echo in [
        'Bearer key-example-789',
        base64Encode(utf8.encode('key-example-789')),
        base64Encode(utf8.encode('Bearer key-example-789')),
      ]) {
        reply = http.Response(
          jsonEncode({
            'messages': [
              {'text': echo},
            ],
          }),
          200,
        );
        await expectLater(service.dispatch(scope, call), denied);
      }
      for (final invalid in [
        r'{"messages":[{"text":"key\u002dexample-789"}]}',
        '{"messages":[{"text":{"tokens":"hidden"}}]}',
        '{"messages":[{"text":["hidden"]}]}',
        '{"messages":[]}',
        'invalid json',
      ]) {
        reply = http.Response(invalid, 200);
        await expectLater(service.dispatch(scope, call), denied);
      }
      reply = http.Response(
        '{"messages":[{"text":"ok"}]}',
        200,
        headers: {'content-encoding': 'br'},
      );
      await expectLater(service.dispatch(scope, call), denied);
      reply = http.Response('debug trace', 403);
      expect(await service.dispatch(scope, call), {'status': 403, 'body': ''});
    },
  );

  test(
    'credentialed calls default to status only and share a persistent daily limit',
    () async {
      final dir = await Directory.systemTemp.createTemp('worker-limit');
      addTearDown(() => dir.delete(recursive: true));
      final statusOnly = {...rule}..remove('responsePath');
      final approval = {
        ...set,
        'approval': hashJson([statusOnly]),
        'dailyLimit': 1,
      };
      final request = {'grant': hashJson(statusOnly)};
      var calls = 0;
      WorkerHttpService service(AuthorityStore store) => WorkerHttpService(
        store,
        CredentialCipher.testKey(),
        (_, _) async => [statusOnly],
        client: () => MockClient((_) async {
          calls++;
          return http.Response('sensitive response', 200);
        }),
      );
      final file = '${dir.path}/authority.db';
      final first = AuthorityStore.open(file);
      try {
        final broker = service(first);
        for (final invalid in [0, -1, 86401, '1', 1.5]) {
          await expectLater(
            broker.manage(did, {...approval, 'dailyLimit': invalid}),
            throwsFormatException,
          );
        }
        await broker.manage(did, approval);
        expect(await broker.dispatch(scope, request), {
          'status': 200,
          'body': '',
        });
        await broker.manage(did, {
          'action': 'remove',
          'game': game,
          'name': 'chat',
        });
      } finally {
        first.close();
      }
      final second = AuthorityStore.open(file);
      addTearDown(second.close);
      final broker = service(second);
      await broker.manage(did, {...approval, 'value': 'rotated'});
      await expectLater(
        broker.dispatch(scope, request),
        throwsA(
          isA<GameAuthorityException>().having(
            (e) => e.code,
            'code',
            'daily_limit',
          ),
        ),
      );
      expect(calls, 1);
      second.db.execute('UPDATE worker_secret_usage SET day=day-1');
      expect(await broker.dispatch(scope, request), {
        'status': 200,
        'body': '',
      });
      expect(calls, 2);
    },
  );

  test('copied ciphertext cannot authorize another secret or game', () async {
    final store = AuthorityStore.open(':memory:');
    addTearDown(store.close);
    final service = WorkerHttpService(
      store,
      CredentialCipher.testKey(),
      (_, _) async => [rule],
      client: () => fail('tampered rows must fail before dispatch'),
    );
    await service.manage(did, set);
    final row = store.db.select('SELECT sealed FROM worker_secrets').single;
    final cipher = CredentialCipher.testKey();
    final aad = jsonEncode([scope, 'chat', 1]);
    expect(
      () => cipher
          .workerSecretCipher('g/$did/3k2a333333333')
          .decrypt(aad, row['sealed']),
      throwsA(isA<CredentialCipherException>()),
    );
    expect(
      () => cipher
          .workerSecretCipher(scope)
          .decrypt(jsonEncode([scope, 'other', 1]), row['sealed']),
      throwsA(isA<CredentialCipherException>()),
    );
  });
}
