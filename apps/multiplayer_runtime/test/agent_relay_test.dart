import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_animation/design.dart';
import 'package:devolve_core/devolve_core.dart';
import 'package:devolve_multiplayer_runtime/multiplayer_runtime.dart';
import 'package:test/test.dart';

Future<({int status, String body})> _postMcp(
  Uri endpoint,
  String? bearer,
  Object payload,
) async {
  final client = HttpClient();
  try {
    final req = await client.postUrl(endpoint);
    if (bearer != null) {
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearer');
    }
    req.headers.contentType = ContentType.json;
    req.add(utf8.encode(payload is String ? payload : jsonEncode(payload)));
    final res = await req.close();
    final body = await utf8.decoder.bind(res).join();
    return (status: res.statusCode, body: body);
  } finally {
    client.close(force: true);
  }
}

void main() {
  test('shared draft through Design Mode and local MCP relay', () async {
    final relay = AgentRelay();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(relay.handle);
    final doc = jsonDecode(
      File(
        '../../packages/devolve_animation/lib/src/spec/launch-strike.json',
      ).readAsStringSync(),
    );
    final draft = AnimationDraft(
      session: 'test',
      slot: 'launch',
      baseline: doc,
      bindings: {
        'actor': AnimationBinding(start: [0, 0, 0], end: [0, 0, -2]),
      },
    );
    final registered = Completer<void>();
    var active = true;
    var previewTime = 0.0;
    final mode = DesignModeController(
      label: 'Animation Workshop',
      relayOrigin: Uri.parse('http://127.0.0.1:${server.port}'),
      onStatus: (s) {
        if (s == 'Listening for your agent.' && !registered.isCompleted)
          registered.complete();
      },
      tools: animationDesignTools(
        () => draft,
        active: () => active,
        preview: (a, t) => previewTime = t,
        storyboard: (_) async => base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aFO8AAAAASUVORK5CYII=',
        ),
      ),
    );
    addTearDown(() async {
      await mode.exit();
      await relay.close();
      await server.close(force: true);
    });
    final pair = await mode.enter();
    await registered.future.timeout(const Duration(seconds: 5));
    var id = 0;
    Future<Json> call(String name, Json args) async {
      final response = await _postMcp(pair.endpoint, pair.bearer, {
        'jsonrpc': '2.0',
        'id': ++id,
        'method': 'tools/call',
        'params': {'name': 'animation_$name', 'arguments': args},
      });
      expect(response.status, 200);
      final items = jsonDecode(response.body)['result']['content'];
      if (name == 'storyboard') {
        expect(items[1]['type'], 'image');
        expect(items[1]['mimeType'], 'image/png');
      }
      return jsonDecode(items.first['text']);
    }

    final state = await call('get', {});
    Json write(int rev, String id) => {
      'session': state['session'],
      'slot': state['slot'],
      'expectedRevision': rev,
      'requestId': id,
    };
    draft.edit([
      {'op': 'moveKey', 'track': 'approach', 'key': 'a1', 't': 610},
    ]);
    final patch = {
      ...write(1, 'raise'),
      'operations': [
        {'op': 'setKeyValue', 'track': 'jump', 'key': 'j1', 'value': 1.5},
      ],
    };
    expect(
      (await call('patch', {...patch, ...write(0, 'old')}))['code'],
      'revision_conflict',
    );
    final result = await call('patch', patch);
    expect(result['revision'], 2);
    expect(await call('patch', patch), result);
    expect(
      (await call('patch', {...patch, 'operations': []}))['code'],
      'request_id_reused',
    );
    expect(draft.clip.sample(300)['actor']!.position[1], 1.5);
    final samples = await call('sample', {});
    final bytes = utf8.encode(jsonEncode(samples)).length;
    print('16 numeric samples: $bytes bytes');
    expect(bytes, lessThan(4096));
    expect(
      (await call('preview', {'action': 'seek', 'timeMs': 600}))['silent'],
      true,
    );
    expect(previewTime, 600);
    expect((await call('undo', write(2, 'back')))['revision'], 3);
    expect(draft.clip.sample(300)['actor']!.position[1], 1.2);
    expect(
      (await call('undo', write(3, 'player')))['code'],
      'history_unavailable',
    );
    expect((await call('redo', write(3, 'forward')))['revision'], 4);
    expect(draft.document['tracks'][0]['keys'][1]['t'], 610);
    await call('storyboard', {});
    active = false;
    expect((await call('get', {}))['code'], 'session_expired');
    await mode.exit();
    expect(draft.dirty, isTrue);
  });

  group('AgentRelay + AgentChannel', () {
    test('end-to-end initialize, tools/list, tools/call (text + PNG), refresh_pairing, stop', () async {
      final relay = AgentRelay(maxRequestBytes: 4 * 1024 * 1024);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final handled = await relay.handle(req);
        if (!handled) {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        }
      });

      final registered = Completer<void>();
      final agentConnected = Completer<String>();
      final fakePng = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4]);
      Map<String, dynamic>? receivedArgs;

      final channel = AgentChannel(
        allowedRelayOrigins: ['http://127.0.0.1:${server.port}'],
        serverName: 'chess-workshop',
        version: '2.0.0',
        instructions: 'Design chess pieces for the live board.',
        tools: [
          AgentTool(
            name: 'set_piece_mesh',
            description: 'Replace a chess piece mesh.',
            inputSchema: const {
              'type': 'object',
              'properties': {
                'piece': {'type': 'string'},
                'triangles': {'type': 'integer'},
              },
              'required': ['piece'],
            },
            handler: (args) {
              receivedArgs = args;
              if (args['piece'] == 'invalid') {
                throw const FormatException('Unknown piece slot.');
              }
              return [
                AgentToolContent.json({'piece': args['piece'], 'saved': false}),
                AgentToolContent.png(fakePng),
              ];
            },
          ),
        ],
        onStatus: (s) {
          if (s == 'Listening for your agent.' && !registered.isCompleted) {
            registered.complete();
          }
        },
        onAgentConnected: (name) {
          if (!agentConnected.isCompleted) agentConnected.complete(name);
        },
      );

      addTearDown(() async {
        channel.stop();
        await relay.close();
        await server.close(force: true);
      });

      final origin = Uri.parse('http://127.0.0.1:${server.port}');
      final pairing = channel.start(origin);
      expect(pairing.claudeCommand, contains('claude mcp add --transport http chess_workshop'));
      expect(pairing.claudeCommand, contains(pairing.bearer));
      expect(pairing.codexCommand, contains('mcp_servers.chess_workshop.url='));
      expect(jsonDecode(pairing.mcpConfigJson), {
        'mcpServers': {
          'chess_workshop': {
            'type': 'http',
            'url': pairing.endpoint.toString(),
            'headers': {'Authorization': 'Bearer ${pairing.bearer}'},
          },
        },
      });
      await registered.future.timeout(const Duration(seconds: 5));

      expect(relay.activePairingCount, 1);

      // 1. initialize
      final initRes = await _postMcp(pairing.endpoint, pairing.bearer, {
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'initialize',
        'params': {
          'protocolVersion': '2025-03-26',
          'clientInfo': {'name': 'claude-code'},
        },
      });
      expect(initRes.status, 200);
      final initJson = jsonDecode(initRes.body) as Map<String, dynamic>;
      final initResult = initJson['result'] as Map<String, dynamic>;
      expect(initResult['serverInfo'], {
        'name': 'chess-workshop',
        'version': '2.0.0',
      });
      expect(
        initResult['instructions'],
        contains('Design chess pieces for the live board.'),
      );
      expect(initResult['instructions'], contains('refresh_pairing'));
      expect(
        await agentConnected.future.timeout(const Duration(seconds: 2)),
        'claude-code',
      );

      // 2. notifications/initialized -> 202
      final notifRes = await _postMcp(pairing.endpoint, pairing.bearer, {
        'jsonrpc': '2.0',
        'method': 'notifications/initialized',
      });
      expect(notifRes.status, 202);

      // 3. tools/list -> refresh_pairing + set_piece_mesh
      final listRes = await _postMcp(pairing.endpoint, pairing.bearer, {
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'tools/list',
      });
      expect(listRes.status, 200);
      final tools =
          ((jsonDecode(listRes.body) as Map<String, dynamic>)['result']
                  as Map<String, dynamic>)['tools']
              as List<dynamic>;
      final names = tools
          .map((t) => (t as Map<String, dynamic>)['name'])
          .toList();
      expect(names, ['refresh_pairing', 'set_piece_mesh']);

      // 4. tools/call -> text + PNG image
      final callRes = await _postMcp(pairing.endpoint, pairing.bearer, {
        'jsonrpc': '2.0',
        'id': 3,
        'method': 'tools/call',
        'params': {
          'name': 'set_piece_mesh',
          'arguments': {'piece': 'knight', 'triangles': 512},
        },
      });
      expect(callRes.status, 200);
      expect(receivedArgs, {'piece': 'knight', 'triangles': 512});
      final callResult =
          (jsonDecode(callRes.body) as Map<String, dynamic>)['result']
              as Map<String, dynamic>;
      expect(callResult['isError'], isFalse);
      final content = callResult['content'] as List<dynamic>;
      expect(content, hasLength(2));
      expect(content[0], {
        'type': 'text',
        'text': '{"piece":"knight","saved":false}',
      });
      expect(content[1], {
        'type': 'image',
        'data': base64Encode(fakePng),
        'mimeType': 'image/png',
      });

      // 5. tool error -> isError: true
      final errRes = await _postMcp(pairing.endpoint, pairing.bearer, {
        'jsonrpc': '2.0',
        'id': 4,
        'method': 'tools/call',
        'params': {
          'name': 'set_piece_mesh',
          'arguments': {'piece': 'invalid'},
        },
      });
      final errResult =
          (jsonDecode(errRes.body) as Map<String, dynamic>)['result']
              as Map<String, dynamic>;
      expect(errResult['isError'], isTrue);
      expect(
        ((errResult['content'] as List<dynamic>).first
            as Map<String, dynamic>)['text'],
        'Unknown piece slot.',
      );

      // 6. refresh_pairing
      final refreshRes = await _postMcp(pairing.endpoint, pairing.bearer, {
        'jsonrpc': '2.0',
        'id': 5,
        'method': 'tools/call',
        'params': {'name': 'refresh_pairing', 'arguments': {}},
      });
      expect(refreshRes.status, 200);
      final refreshText =
          ((((jsonDecode(refreshRes.body) as Map<String, dynamic>)['result']
                          as Map<String, dynamic>)['content']
                      as List<dynamic>)
                  .first
              as Map<String, dynamic>)['text'] as String;
      final schedule = jsonDecode(refreshText) as Map<String, dynamic>;
      expect(schedule['expiresAt'], isA<String>());
      expect(schedule['refreshAt'], isA<String>());
      expect(schedule['pairAgainBy'], isA<String>());

      // 7. stop() revokes immediately -> 410 Gone
      channel.stop();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final afterStop = await _postMcp(pairing.endpoint, pairing.bearer, {
        'jsonrpc': '2.0',
        'id': 6,
        'method': 'ping',
      });
      expect(afterStop.status, 410);
      expect(relay.activePairingCount, 0);
    });

    test('rejects invalid bearer, oversized payload, and unknown tools', () async {
      final relay = AgentRelay(maxRequestBytes: 512);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) => relay.handle(req));

      final registered = Completer<void>();
      final channel = AgentChannel(
        allowedRelayOrigins: ['http://127.0.0.1:${server.port}'],
        serverName: 'tiny-game',
        tools: const [],
        onStatus: (s) {
          if (s == 'Listening for your agent.' && !registered.isCompleted) {
            registered.complete();
          }
        },
      );
      addTearDown(() async {
        channel.stop();
        await relay.close();
        await server.close(force: true);
      });

      final pairing = channel.start(Uri.parse('http://127.0.0.1:${server.port}'));
      await registered.future.timeout(const Duration(seconds: 5));

      // Missing bearer -> 401
      final noAuth = await _postMcp(pairing.endpoint, null, {
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'ping',
      });
      expect(noAuth.status, 401);

      // Wrong bearer -> 401
      final badAuth = await _postMcp(
        pairing.endpoint,
        '0' * 64,
        {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'},
      );
      expect(badAuth.status, 401);

      // Oversized body -> 413
      final big = await _postMcp(pairing.endpoint, pairing.bearer, {
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'ping',
        'params': {'pad': 'x' * 1024},
      });
      expect(big.status, 413);

      // Unknown tool -> JSON-RPC -32602
      final unknown = await _postMcp(pairing.endpoint, pairing.bearer, {
        'jsonrpc': '2.0',
        'id': 3,
        'method': 'tools/call',
        'params': {'name': 'does_not_exist'},
      });
      expect(unknown.status, 200);
      final err =
          (jsonDecode(unknown.body) as Map<String, dynamic>)['error']
              as Map<String, dynamic>;
      expect(err['code'], -32602);
    });

    test('expires pairing automatically and notifies tab', () async {
      final relay = AgentRelay(
        leaseDuration: const Duration(milliseconds: 120),
        maxLifetime: const Duration(seconds: 1),
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) => relay.handle(req));

      final expired = Completer<void>();
      final channel = AgentChannel(
        allowedRelayOrigins: ['http://127.0.0.1:${server.port}'],
        serverName: 'short-lease',
        tools: const [],
        onExpired: () {
          if (!expired.isCompleted) expired.complete();
        },
      );
      addTearDown(() async {
        channel.stop();
        await relay.close();
        await server.close(force: true);
      });

      final pairing = channel.start(Uri.parse('http://127.0.0.1:${server.port}'));
      await expired.future.timeout(const Duration(seconds: 3));
      expect(channel.active, isFalse);

      final afterExpiry = await _postMcp(pairing.endpoint, pairing.bearer, {
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'ping',
      });
      expect(afterExpiry.status, 410);
    });

    test('throttles excessive MCP requests per IP with 429', () async {
      final relay = AgentRelay(mcpRequestsPerIpPerMinute: 2);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) => relay.handle(req));

      addTearDown(() async {
        await relay.close();
        await server.close(force: true);
      });

      final endpoint = Uri.parse(
        'http://127.0.0.1:${server.port}/agent/mcp/${'a' * 64}',
      );
      final r1 = await _postMcp(endpoint, '0' * 64, {'method': 'ping'});
      final r2 = await _postMcp(endpoint, '0' * 64, {'method': 'ping'});
      final r3 = await _postMcp(endpoint, '0' * 64, {'method': 'ping'});

      expect(r1.status, 401);
      expect(r2.status, 401);
      expect(r3.status, 429);
    });
  });
}
