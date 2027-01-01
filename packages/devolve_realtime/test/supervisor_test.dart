import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:devolve_realtime/client.dart';
import 'package:devolve_realtime/devolve_realtime.dart';
import 'package:test/test.dart';

class _TestAuthority implements WorldModule {
  _TestAuthority({this.capacity = 8});

  @override
  final int capacity;
  @override
  int tick = 0;
  @override
  double elapsed = 0;

  late WorldSink _sink;
  final Map<int, String> peers = {};
  final List<String> log = [];

  @override
  void attachSink(WorldSink sink) => _sink = sink;
  @override
  void onJoin(int slot, String peerId) => peers[slot] = peerId;
  @override
  void onReconnect(int slot) => log.add('reconnect:$slot');
  @override
  void onDisconnect(int slot) {}
  @override
  void onLeave(int slot) => peers.remove(slot);
  @override
  void onInput(int slot, Uint8List bytes) {
    log.add(utf8.decode(bytes));
    _sink.send(bytes);
  }

  @override
  void update(double seconds) {
    elapsed += seconds;
    tick++;
  }

  @override
  void dispose() {}
}

WorldSupervisor _supervisor({
  int maxWorlds = 16,
  int maxReservedCapacity = 64,
  Duration idleTtl = const Duration(seconds: 10),
}) => WorldSupervisor(
  worldBuilder: (worldKey, config) => (
    instance: WorldInstance(
      _TestAuthority(capacity: (config['capacity'] as int?) ?? 8),
      simulationHz: (config['hz'] as int?) ?? 60,
      worldKey: worldKey,
    ),
    destroyOnIdle: false,
    onDispose: null,
  ),
  maxWorlds: maxWorlds,
  maxReservedCapacity: maxReservedCapacity,
  idleTtl: idleTtl,
);

Future<WorldClient> _join(WorldSupervisor sup, SupervisedWorld world) async {
  final pair = MemoryTransportPair();
  final client = WorldClient(
    uri: Uri.parse('memory://world'),
    connector: () async {
      unawaited(sup.attach(world.key, pair.b));
      return pair.a;
    },
  );
  await client.connect();
  return client;
}

Future<void> until(bool Function() done, [String label = '']) async {
  final end = DateTime.now().add(const Duration(seconds: 5));
  while (!done()) {
    if (DateTime.now().isAfter(end)) fail('Timed out $label');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  test('warm World joins fetch current invites, allowlists, status, and deletion', () async {
    const host = 'did:plc:host';
    const key = 'official-lobby.v1';
    const player = 'did:plc:player';
    var builds = 0;
    Map<String, dynamic>? record = {
      'game': 'at://$host/gg.devolve.game.catalog/3k2a333333333',
      'status': 'active',
      'capacity': 4,
    };
    final realtime = RealtimeServer(
      authenticatePlayer: (_) => player,
      fetchWorldRecord: (_, rkey) async {
        expect(rkey, key);
        return record;
      },
      worldBuilder: (key, _) {
        builds++;
        return (
          instance: WorldInstance(_TestAuthority(), worldKey: key),
          destroyOnIdle: true,
          onDispose: null,
        );
      },
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(realtime.handle);
    addTearDown(() async {
      await realtime.close();
      await server.close(force: true);
    });
    final url = 'ws://127.0.0.1:${server.port}/play/$host/$key';
    final socket = await WebSocket.connect(url);
    unawaited(socket.drain<void>());
    addTearDown(socket.close);
    expect(realtime.supervisor.worlds.length, 1);

    Future<void> denied(String query, int status) => expectLater(
      WebSocket.connect(url + query),
      throwsA(isA<WebSocketException>().having(
        (error) => error.httpStatusCode, 'HTTP status code', status,
      )),
    );

    record['inviteHash'] = sha256.convert(utf8.encode('new')).toString();
    await denied('?invite=old', 403);
    record['allowedDids'] = ['did:plc:other'];
    await denied('?invite=new', 403);
    record['allowedDids'] = [player];
    record['status'] = 'paused';
    await denied('?invite=new', 403);
    record['status'] = 'active';
    final admitted = await WebSocket.connect('$url?invite=new');
    unawaited(admitted.drain<void>());
    addTearDown(admitted.close);
    record = null;
    await denied('?invite=new', 404);
    expect(builds, 1);
  });

  test(
    'invite-only worlds require valid restrictions before wake and on rejoin',
    () async {
      const host = 'did:plc:host';
      const tid = '3k2a333333333';
      const player = 'did:plc:player';
      var builds = 0;
      final record = <String, dynamic>{
        'game': 'at://$host/gg.devolve.game.catalog/$tid',
        'listed': false,
        'status': 'active',
        'capacity': 4,
      };
      final realtime = RealtimeServer(
        authenticatePlayer: (request) => request.uri.queryParameters['did'],
        fetchWorldRecord: (_, _) async => record,
        worldBuilder: (key, _) {
          builds++;
          return (
            instance: WorldInstance(_TestAuthority(), worldKey: key),
            destroyOnIdle: true,
            onDispose: null,
          );
        },
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen(realtime.handle);
      addTearDown(() async {
        await realtime.close();
        await server.close(force: true);
      });
      Future<WebSocket> connect({String? invite, String did = player}) =>
          WebSocket.connect(
            Uri(
              scheme: 'ws',
              host: '127.0.0.1',
              port: server.port,
              path: '/play/$host/$tid',
              queryParameters: {'did': did, 'invite': ?invite},
            ).toString(),
          );
      final rejected = throwsA(isA<WebSocketException>());
      record['status'] = 'paused';
      await expectLater(connect(), rejected);
      record['status'] = 'active';
      record['inviteHash'] = sha256.convert([]).toString();
      await expectLater(connect(), rejected);
      record['inviteHash'] = sha256.convert(utf8.encode('secret')).toString();
      record['allowedDids'] = [player];
      await expectLater(connect(invite: 'wrong'), rejected);
      await expectLater(
        connect(invite: 'secret', did: 'did:plc:other'),
        rejected,
      );
      expect(builds, 0);
      final socket = await connect(invite: 'secret');
      addTearDown(socket.close);
      unawaited(socket.drain<void>());
      await expectLater(connect(), rejected);
      await expectLater(
        connect(invite: 'secret', did: 'did:plc:other'),
        rejected,
      );
      expect(builds, 1);
    },
  );

  test('a seated DID replaces its socket when the world is full', () async {
    const hostDid = 'did:plc:host';
    const tid = '3k2a222222222';
    const player = 'did:plc:player';
    final authority = _TestAuthority(capacity: 1);
    final realtime = RealtimeServer(
      requirePlayTicket: false,
      authenticatePlayer: (request) => request.uri.queryParameters['did'],
      worldBuilder: (key, _) => (
        instance: WorldInstance(authority, worldKey: key),
        destroyOnIdle: true,
        onDispose: null,
      ),
      fetchWorldRecord: (_, _) async => {
        'game': 'at://$hostDid/gg.devolve.game.catalog/$tid',
        'capacity': 1,
        'expiresAt': DateTime.now()
            .toUtc()
            .add(const Duration(hours: 1))
            .toIso8601String(),
        'config': {'capacity': 1},
      },
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(realtime.handle);
    addTearDown(() async {
      await realtime.close();
      await server.close(force: true);
    });
    String url(String did) =>
        'ws://127.0.0.1:${server.port}/play/$hostDid/$tid?did=$did';

    final stale = await WebSocket.connect(url(player));
    final staleClosed = stale.drain<void>();
    addTearDown(stale.close);
    await until(() => authority.peers.length == 1);
    await expectLater(
      WebSocket.connect(url('did:plc:other')),
      throwsA(isA<WebSocketException>()),
    );

    final replacement = await WebSocket.connect(url(player));
    unawaited(replacement.drain<void>());
    addTearDown(replacement.close);
    await staleClosed.timeout(const Duration(seconds: 5));
    expect(stale.closeCode, 1000);
    expect(stale.closeReason, 'Reconnected elsewhere');
    expect(authority.peers, {1: player});
    expect(authority.log, ['reconnect:1']);
  });

  test(
    'allowedDids rejects unseated players BEFORE waking a cold world and does not poison concurrent joins',
    () async {
      const hostDid = 'did:plc:host';
      const tid = '3k2a333333333';
      const alice = 'did:plc:alice';
      const bob = 'did:plc:bob';
      const mallory = 'did:plc:mallory';
      var worldBuilds = 0;
      var recordFetches = 0;
      Completer<void>? fetchGate;

      final realtime = RealtimeServer(
        requirePlayTicket: false,
        authenticatePlayer: (request) => request.uri.queryParameters['did'],
        worldBuilder: (key, _) {
          worldBuilds++;
          return (
            instance: WorldInstance(_TestAuthority(capacity: 2), worldKey: key),
            destroyOnIdle: true,
            onDispose: null,
          );
        },
        fetchWorldRecord: (_, _) async {
          recordFetches++;
          final gate = fetchGate;
          if (gate != null) await gate.future;
          return {
            'game': 'at://$hostDid/gg.devolve.game.catalog/$tid',
            'capacity': 2,
            'allowedDids': [alice, bob],
            'expiresAt': DateTime.now()
                .toUtc()
                .add(const Duration(hours: 1))
                .toIso8601String(),
            'config': {'capacity': 2},
          };
        },
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final concurrentRequests = Completer<void>();
      var arrivals = 0;
      server.listen((request) async {
        final handled = realtime.handle(request);
        if (fetchGate != null && ++arrivals == 2) concurrentRequests.complete();
        await handled;
      });
      addTearDown(() async {
        await realtime.close();
        await server.close(force: true);
      });
      String url([String? did]) => did == null
          ? 'ws://127.0.0.1:${server.port}/play/$hostDid/$tid'
          : 'ws://127.0.0.1:${server.port}/play/$hostDid/$tid?did=$did';

      // 1. Unseated & anonymous callers fail with 403 WITHOUT waking the world.
      await expectLater(
        WebSocket.connect(url(mallory)),
        throwsA(isA<WebSocketException>()),
      );
      await expectLater(
        WebSocket.connect(url()),
        throwsA(isA<WebSocketException>()),
      );
      expect(worldBuilds, 0);
      expect(realtime.supervisor.worlds, isEmpty);

      // 2. Concurrent cold join by Mallory and Alice coalesces the PDS fetch,
      //    rejects Mallory, wakes the world once, and admits Alice.
      fetchGate = Completer<void>();
      final fetchesBefore = recordFetches;
      final malloryJoin = expectLater(
        WebSocket.connect(url(mallory)),
        throwsA(isA<WebSocketException>()),
      );
      final aliceFuture = WebSocket.connect(url(alice));
      await concurrentRequests.future;
      fetchGate.complete();
      fetchGate = null;

      await malloryJoin;
      final aliceSocket = await aliceFuture;
      unawaited(aliceSocket.drain<void>());
      addTearDown(aliceSocket.close);
      expect(recordFetches - fetchesBefore, 1);
      expect(worldBuilds, 1);

      // 3. Warm world still blocks Mallory while admitting Bob.
      await expectLater(
        WebSocket.connect(url(mallory)),
        throwsA(isA<WebSocketException>()),
      );
      final bobSocket = await WebSocket.connect(url(bob));
      unawaited(bobSocket.drain<void>());
      addTearDown(bobSocket.close);
      expect(worldBuilds, 1);
    },
  );

  test(
    'text input is converted and limited by its UTF-8 byte length',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final accepted = Completer<ServerWebSocketConnection>();
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        accepted.complete(
          ServerWebSocketConnection(socket, maxBytesPerSecond: 3),
        );
      });
      final socket = await WebSocket.connect('ws://127.0.0.1:${server.port}');
      final done = socket.drain<void>();
      addTearDown(socket.close);
      final connection = await accepted.future;
      final received = connection.messages.toList();
      connection.start();
      socket.add('éé');
      await done.timeout(const Duration(seconds: 5));
      expect(socket.closeCode, 1008);
      expect(await received, isEmpty);
    },
  );

  test('N worlds tick on one master timer', () async {
    final sup = _supervisor();
    addTearDown(sup.close);
    final r1 = await sup.createWorldAsync(config: {'capacity': 4, 'hz': 60});
    final r2 = await sup.createWorldAsync(config: {'capacity': 4, 'hz': 30});
    sup.pumpSeconds(1.0);
    expect(r1.instance.tick, greaterThanOrEqualTo(59));
    expect(r2.instance.tick, greaterThanOrEqualTo(29));
  });

  test('idle reap stops ticking, join restarts with state kept', () async {
    final sup = _supervisor(idleTtl: const Duration(seconds: 5));
    addTearDown(sup.close);
    final world = await sup.createWorldAsync(config: {'capacity': 4});
    final c1 = await _join(sup, world);
    c1.sendBytes(utf8.encode('hello'));
    await until(
      () => (world.instance.module as _TestAuthority).log.contains('hello'),
    );
    await c1.close();
    await until(() => world.peerCount == 0, 'peer gone');

    sup.pumpSeconds(6.0);
    expect(world.reaped, isTrue);
    final tickWhenReaped = world.instance.tick;
    sup.pumpSeconds(2.0);
    expect(world.instance.tick, tickWhenReaped);
    expect(sup.world(world.key), same(world));

    final c2 = await _join(sup, world);
    addTearDown(c2.close);
    expect(world.reaped, isFalse);
    expect((world.instance.module as _TestAuthority).log, ['hello']);
  });

  test('capacity shedding: maxWorlds and reserved capacity', () async {
    final sup = _supervisor(maxWorlds: 2, maxReservedCapacity: 10);
    addTearDown(sup.close);
    await sup.createWorldAsync(config: {'capacity': 6});
    await expectLater(
      sup.createWorldAsync(config: {'capacity': 6}),
      throwsA(
        isA<WorldException>().having((e) => e.code, 'code', 'quota_exceeded'),
      ),
    );
    await sup.createWorldAsync(config: {'capacity': 4});
    await expectLater(
      sup.createWorldAsync(config: {'capacity': 1}),
      throwsA(
        isA<WorldException>().having((e) => e.code, 'code', 'quota_exceeded'),
      ),
    );
  });

  test('destroy closes peers with 1001 and is idempotent', () async {
    final sup = _supervisor();
    addTearDown(sup.close);
    final world = await sup.createWorldAsync(config: {'capacity': 4});
    final pair = MemoryTransportPair();
    await sup.attach(world.key, pair.b);
    await sup.destroy(world.key);
    await sup.destroy(world.key);
    expect(sup.world(world.key), isNull);
    expect(pair.a.open, isFalse);
    expect(
      () => sup.attach(world.key, pair.b),
      throwsA(isA<WorldException>().having((e) => e.code, 'code', 'not_found')),
    );
  });
}
