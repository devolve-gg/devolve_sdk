import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_core/devolve_core.dart';
import 'package:devolve_publishing/devolve_publishing.dart' show fileCid;
import 'package:devolve_realtime/devolve_realtime.dart' show PlayTicketSigner;
import 'package:devolve_multiplayer_runtime/multiplayer_runtime.dart';
import 'package:test/test.dart';

/// Runs the shipped node entry point in its own process and package context.
Future<({Uri origin, Future<void> Function() stop})> startNode(
  List<String> args,
  Map<String, String> environment,
) async {
  final process = await Process.start(
    Platform.resolvedExecutable,
    ['--packages=.dart_tool/package_config.json', 'bin/node.dart', ...args],
    workingDirectory: '../appview',
    environment: environment,
    includeParentEnvironment: false,
  );
  final errors = process.stderr.transform(utf8.decoder).join();
  var stopped = false;
  Future<void> stop() async {
    if (stopped) return;
    stopped = true;
    process.kill();
    await process.exitCode.timeout(
      const Duration(seconds: 8),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return process.exitCode;
      },
    );
  }

  addTearDown(stop);
  final ready = Completer<int>();
  process.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen(
        (line) {
          final match = RegExp(r'listening on [^:]+:(\d+)').firstMatch(line);
          if (match != null && !ready.isCompleted)
            ready.complete(int.parse(match[1]!));
        },
        onDone: () async {
          if (!ready.isCompleted) ready.completeError(StateError(await errors));
        },
      );
  final port = await ready.future.timeout(const Duration(seconds: 15));
  return (origin: Uri.parse('http://127.0.0.1:$port'), stop: stop);
}

void main() {
  test('/wasm joins, saves and restores with the directory stopped', () async {
    final root = Directory.systemTemp.createTempSync('devolve-outage-');
    addTearDown(() => root.deleteSync(recursive: true));
    const owner = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
    const authority = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
    const tid = '3k2a222222222';
    final worldRkey = 'ranked-${'x' * 505}';
    const catalog = 'gg.devolve.game.catalog';
    const game = 'at://$owner/$catalog/$tid';
    const build = 'gg.devolve.game.build';
    final wasm = File('test/fixtures/binary-physics.wasm').readAsBytesSync();
    final blob = fileCid(wasm);
    final primaryBlob = fileCid(Uint8List.fromList([...wasm, 0, 2, 1, 120]));
    var worldBlob = 'bafkreia${'z' * 52}';
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    final pds = 'http://127.0.0.1:${server.port}';
    var creates = 0;
    var pdsRecordWrites = 0;
    server.listen((req) async {
      final q = req.uri.queryParameters;
      Object? data;
      switch (req.uri.path) {
        case '/$owner':
          data = {
            'id': owner,
            'service': [
              {
                'id': '#atproto_pds',
                'type': 'AtprotoPersonalDataServer',
                'serviceEndpoint': pds,
              },
            ],
          };
        case '/xrpc/com.atproto.repo.getRecord':
          switch (q['collection']) {
            case 'gg.devolve.world':
              data = {
                'value': {
                  'game': game,
                  'capacity': 2,
                  'config': {'blob': worldBlob, 'tickHz': 60, 'capacity': 64},
                  'expiresAt': DateTime.now()
                      .toUtc()
                      .add(const Duration(hours: 1))
                      .toIso8601String(),
                },
              };
            case catalog:
              data = {
                'uri': game,
                'value': {
                  r'$type': catalog,
                  'release':
                      'at://$owner/$build/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
                },
              };
            case build:
              data = {
                'value': {
                  'services': ['stateless-worker', 'stateful-worker'],
                  'worker': {
                    'module': 'worker.wasm',
                    'modules': ['alternate.wasm'],
                    'abi': 1,
                    'world': {
                      'callers': ['publisher'],
                      'capacity': 2,
                      'tickHz': 0,
                    },
                  },
                  'files': [
                    {'path': 'worker.wasm', 'cid': primaryBlob},
                    {'path': 'alternate.wasm', 'cid': blob},
                  ],
                },
              };
          }
        case '/xrpc/com.atproto.sync.getBlob':
          expect(q['cid'], blob);
          req.response.add(wasm);
        case '/xrpc/com.atproto.server.createInviteCode':
          data = {'code': 'invite'};
        case '/xrpc/com.atproto.server.createAccount':
          creates++;
          data = {'did': authority};
        case '/xrpc/com.atproto.server.createSession':
        case '/xrpc/com.atproto.server.refreshSession':
          data = {
            'did': authority,
            'accessJwt': 'pds-access',
            'refreshJwt': 'refresh',
          };
        case '/xrpc/com.atproto.server.revokeAppPassword':
          data = {};
        case '/xrpc/com.atproto.server.createAppPassword':
          data = {'password': 'app-password'};
        case '/xrpc/com.atproto.repo.putRecord':
          pdsRecordWrites++;
          req.response.statusCode = 500;
        default:
          req.response.statusCode = 404;
      }
      if (data != null) req.response.write(jsonEncode(data));
      await req.response.close();
    });

    final reserved = await ServerSocket.bind('127.0.0.1', 0);
    final appPort = reserved.port;
    await reserved.close();
    final app = await startNode([], {
      'NODE_CONFIG_JSON': jsonEncode({
        'publicBaseUrl': 'http://127.0.0.1:$appPort',
        'dataDir': '${root.path}/appview',
        'nodeSecret': 'a' * 32,
        'listen': {'address': '127.0.0.1', 'port': appPort},
        'hub': {
          'firehoseUrl':
              'ws://127.0.0.1:${server.port}/xrpc/com.atproto.sync.subscribeRepos',
        },
      }),
    });
    final policyToken = 'p' * 32;
    final authToken = 'w' * 32;
    final policy = await startNode(
      ['moderation'],
      {
        'MODERATION_DB': '${root.path}/appview/policy.db',
        'MODERATION_PORT': '0',
        'WORKER_INTERNAL_TOKEN': policyToken,
      },
    );
    await app.stop();
    Map<String, String> authEnv(int port) => {
      'AUTHORITY_PORT': '$port',
      'AUTHORITY_ALLOW_PRIVATE_NETWORK': 'true',
      'AUTHORITY_DATA_DIR': '${root.path}/authority',
      'AUTHORITY_PDS_URL': pds,
      'AUTHORITY_PLC_DIRECTORY': pds,
      'AUTHORITY_HANDLE_DOMAIN': 'example.test',
      'AUTHORITY_MODERATION_URL': '${policy.origin}',
      'AUTHORITY_MODERATION_TOKEN': policyToken,
      'AUTHORITY_CREDENTIALS_KEY': base64Encode(List.filled(32, 42)),
      'WORKER_INTERNAL_TOKEN': authToken,
      'PDS_ADMIN_PASSWORD': 'test-password',
    };
    var auth = await startNode(['authority'], authEnv(0));
    final authPort = auth.origin.port;
    final ticketSecret = 't' * 32;
    final signer = PlayTicketSigner(ticketSecret);
    final binary = ['debug', 'release']
        .map((mode) => File('wasm_host/target/$mode/devolve-wasm-host'))
        .firstWhere((f) => f.existsSync());
    Future<({MultiplayerRuntime runtime, Uri url})> worker() async {
      final runtime = MultiplayerRuntime({
        'WORKER_AUTHORITY_URL': 'http://127.0.0.1:$authPort',
        'WORKER_AUTHORITY_TOKEN': authToken,
        'WORKER_MODERATION_URL': '${policy.origin}',
        'WORKER_MODERATION_TOKEN': policyToken,
        'WORKER_ALLOW_PRIVATE_NETWORK': 'true',
        'WORKER_PLC_DIRECTORY': pds,
        'WORKER_WASM_HOST': binary.absolute.path,
        'WORKER_WASM_PROCS': '1',
        'PLAY_TICKET_SECRET': ticketSecret,
      });
      addTearDown(runtime.close);
      final ports = await runtime.start(InternetAddress.loopbackIPv4, 0, 0);
      return (
        runtime: runtime,
        url: Uri.parse('http://127.0.0.1:${ports.worlds}'),
      );
    }

    WorldInvite invite(Uri url, {String did = owner}) => WorldInvite.forWorld(
      nodeUrl: url,
      worldKey: '$owner/$worldRkey',
      route: 'wasm',
      ticket: signer.issue(did: did, hostDid: owner, tid: worldRkey),
    );

    Future<void> step(Uri url, double dx, double expected) async {
      final player = await Devolve.node('$url').worlds.join(invite(url));
      try {
        final frame = player.messages.firstWhere(
          (bytes) =>
              bytes.length == 16 &&
              ByteData.sublistView(bytes).getFloat32(0, Endian.little) ==
                  expected,
        );
        final input = Uint8List(4);
        ByteData.sublistView(input).setFloat32(0, dx, Endian.little);
        player.sendBytes(input);
        final result = await frame.timeout(const Duration(seconds: 5));
        expect(
          ByteData.sublistView(result).getFloat32(0, Endian.little),
          expected,
        );
      } finally {
        await player.close();
      }
    }

    final first = await worker();
    await expectLater(
      WebSocket.connect(invite(first.url).url.toString()),
      throwsA(
        isA<WebSocketException>().having(
          (e) => e.httpStatusCode,
          'status',
          400,
        ),
      ),
    );
    worldBlob = blob;
    await expectLater(
      WebSocket.connect(invite(first.url, did: authority).url.toString()),
      throwsA(
        isA<WebSocketException>().having(
          (e) => e.httpStatusCode,
          'status',
          403,
        ),
      ),
    );
    await step(first.url, 5.5, 5.5);
    final room = first.runtime.realtime!.supervisor.world(
      'wasm/$owner/$worldRkey',
    )!;
    expect(room.instance.module.capacity, 2);
    expect((room.instance.module as WasmWorldAuthority).config.tickHz, 0);
    await first.runtime.close();
    expect(pdsRecordWrites, 0);
    expect(creates, 1);
    final second = await worker();
    await auth.stop();
    final client = HttpClient();
    try {
      final uri = invite(second.url).url.replace(scheme: 'http');
      final req = await client.getUrl(uri);
      req.headers.set('Connection', 'Upgrade');
      req.headers.set('Upgrade', 'websocket');
      req.headers.set('Sec-WebSocket-Version', '13');
      req.headers.set('Sec-WebSocket-Key', base64Encode(List.filled(16, 1)));
      final res = await req.close();
      expect(res.statusCode, 503);
      expect(
        jsonDecode(await utf8.decoder.bind(res).join())['error']['code'],
        'authority_unavailable',
      );
    } finally {
      client.close(force: true);
    }
    expect(pdsRecordWrites, 0);
    auth = await startNode(['authority'], authEnv(authPort));
    await step(second.url, 1.0, 6.5);
    expect(creates, 1);
  }, timeout: const Timeout(Duration(minutes: 1)));
}
