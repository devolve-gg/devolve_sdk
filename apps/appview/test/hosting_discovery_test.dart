import 'dart:convert';
import 'dart:io';

import 'package:devolve_node/devolve_node.dart';
import 'package:devolve_publishing/devolve_publishing.dart' show hostServices;
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

void main() {
  test('AppView serves the configured CDN hosting discovery', () async {
    final cdn = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => cdn.close(force: true));
    final gateway = 'http://127.0.0.1:${cdn.port}';
    cdn.listen((request) async {
      expect(request.uri.path, '/.well-known/devolve-hosting');
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'service': 'devolve-game-cdn',
          'version': 1,
          'origins': {
            'gateway': gateway,
            'publisher': 'https://publisher.example.com',
            'storagePds': 'https://storage.example.com',
          },
          'services': ['stateless-worker', 'stateful-worker'],
        }),
      );
      await request.response.close();
    });
    final data = await Directory.systemTemp.createTemp('hosting-discovery-');
    addTearDown(() => data.delete(recursive: true));
    const appView = 'http://127.0.0.1:8787';
    final node = await startNode(
      NodeConfig(
        listen: const NodeListen(address: '127.0.0.1', port: 0),
        publicBaseUrl: appView,
        nodeSecret: 'v' * 32,
        apiKeys: const {},
        dataDir: data.path,
        allowedOrigins: const [],
        limits: const NodeLimits(
          maxWorlds: 10,
          maxReservedCapacity: 40,
          idleTtlSeconds: 60,
          connectionsPerIpPerMinute: 30,
        ),
        joinTokenTtlSeconds: 600,
        physics: false,
      ),
      environment: {'GAME_ORIGIN': gateway},
    );
    addTearDown(() => stopNode(node));
    final client = http.Client();
    addTearDown(client.close);
    final host = Uri.parse('http://127.0.0.1:${node.port}');
    final document = await hostServices(client, host, ['stateful-worker']);
    expect(document['origins'], {
      'gateway': gateway,
      'appview': appView,
      'publisher': 'https://publisher.example.com',
      'storagePds': 'https://storage.example.com',
    });
    final path = host.resolve('/.well-known/devolve-hosting');
    final head = await client.head(path);
    expect(head.statusCode, 200);
    expect(head.body, isEmpty);
    expect((await client.post(path)).statusCode, 405);
  });

  test('startup refuses a runtimeNodes name with no worker token', () async {
    final data = await Directory.systemTemp.createTemp('runtime-nodes-');
    addTearDown(() => data.delete(recursive: true));
    NodeConfig config() => NodeConfig(
      listen: const NodeListen(address: '127.0.0.1', port: 0),
      publicBaseUrl: 'http://127.0.0.1:8787',
      nodeSecret: 'v' * 32,
      apiKeys: const {},
      dataDir: data.path,
      allowedOrigins: const [],
      limits: const NodeLimits(
        maxWorlds: 10,
        maxReservedCapacity: 40,
        idleTtlSeconds: 60,
        connectionsPerIpPerMinute: 30,
      ),
      joinTokenTtlSeconds: 600,
      physics: false,
      hub: const NodeHub(
        firehoseUrl: 'wss://pds.example.com/xrpc/com.atproto.sync.subscribeRepos',
        runtimeNodes: ['runtime', 'typo'],
      ),
    );
    await expectLater(
      startNode(
        config(),
        environment: {
          'WORKER_INTERNAL_TOKENS': 'runtime:${'r' * 32}',
        },
      ),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('runtimeNodes names nodes with no worker token: typo'),
        ),
      ),
    );
  });
}
