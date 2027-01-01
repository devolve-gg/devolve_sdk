import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_core/devolve_core.dart';
import 'package:devolve_publishing/devolve_publishing.dart' show fileCid;
import 'package:devolve_realtime/devolve_realtime.dart'
    show PlayTicketSigner, RuntimeSampler, runtimeDay;
import 'package:devolve_multiplayer_runtime/multiplayer_runtime.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:physics_react3d/physics_react3d.dart';
import 'package:test/test.dart';

const _publisherDid = 'did:plc:cccccccccccccccccccccccc';
const _aliceDid = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
const _bobDid = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
const _gameUri = 'at://$_publisherDid/gg.devolve.game.catalog/3k2a222222222';
const _worldId = WorldId(_aliceDid, '3k2a777777777');

void main() {
  test(
    'runtime gives Physics default message rate headroom and respects overrides',
    () async {
      for (final (generic, physicsRate) in [
        (null, null),
        ('45', null),
        ('45', '90'),
      ]) {
        final runtime = MultiplayerRuntime(
          {
            'REALTIME_MAX_INBOUND_MSGS_PER_SEC': ?generic,
            'REALTIME_PHYSICS_MAX_INBOUND_MSGS_PER_SEC': ?physicsRate,
          },
          resolveRelease: (_) async => ResolvedGameRelease(
            scope: 'g/$_publisherDid/3k2a222222222',
            physics: const ResolvedPhysicsCapability(),
          ),
        );
        try {
          final supervisor = runtime.realtime!.supervisor;
          final relay = await supervisor.createWorldAsync(
            config: {'game': _gameUri, 'service': 'relay', 'capacity': 4},
          );
          final physics = await supervisor.createWorldAsync(
            config: {'game': _gameUri, 'service': 'physics', 'capacity': 4},
            caller: (identity: _aliceDid, guest: false),
          );
          expect(
            relay.instance.maxInboundMessagesPerSecond,
            int.parse(generic ?? '30'),
          );
          expect(
            physics.instance.maxInboundMessagesPerSecond,
            int.parse(physicsRate ?? generic ?? '120'),
          );
        } finally {
          await runtime.close();
        }
      }
    },
  );

  test('WorldModuleRouter routes stock-relay games to native RelayWorldModule without Wasm', () async {
    final host = WasmHost('/nonexistent-wasm-host-must-not-be-invoked');
    final wasmFactory = WasmAuthorityFactory(
      host: host,
      loadModule: (_) async => throw StateError('Wasm must not be loaded for relay games'),
    );
    final router = WorldModuleRouter(
      wasmFactory: wasmFactory,
      resolveRelease: (uri) async {
        expect(uri, _gameUri);
        return const ResolvedGameRelease(
          scope: 'g/$_publisherDid/3k2a222222222',
        );
      },
    );

    final record = WorldRecordData(
      gameUri: _gameUri,
      listed: true,
      hosting: WorldHosting.managed,
      capacity: 4,
      createdAt: DateTime.now().toUtc(),
    ).toJson();
    final signer = PlayTicketSigner('local-router-test-key');
    final realtime = RealtimeServer(
      worldBuilder: router.build,
      playTicketSigner: signer,
      fetchWorldRecord: (did, key) async => record,
    );
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen(realtime.handle);
    addTearDown(() async {
      await server.close(force: true);
      await realtime.close();
    });

    final origin = Uri.parse('http://127.0.0.1:${server.port}');
    final playUrl = Uri.https('play.example.com', '/g/chess');
    final reads = MockClient((request) async {
      final body = request.url.host == 'plc.directory'
          ? {
              'id': _aliceDid,
              'service': [
                {
                  'id': '#atproto_pds',
                  'type': 'AtprotoPersonalDataServer',
                  'serviceEndpoint': 'https://pds.example.com',
                },
              ],
            }
          : {'uri': _worldId.atUri, 'cid': 'current', 'value': record};
      return http.Response(jsonEncode(body), 200);
    });

    ({Devolve sdk, AuthenticatedUser user}) makeClient(String did) {
      final sdk = Devolve(
        game: _gameUri,
        appView: origin,
        realtimeOrigin: origin,
        playUrl: playUrl,
        publicClient: reads,
        ticketProvider: (id) async =>
            signer.issue(did: did, hostDid: id.hostDid, tid: id.rkey),
      );
      final user = sdk.attachSession(
        PlayerSession.authorized(
          did: did,
          pdsUrl: Uri.https('pds.example.com'),
          client: reads,
        ),
      );
      return (sdk: sdk, user: user);
    }

    final alice = makeClient(_aliceDid);
    final bob = makeClient(_bobDid);
    final link = playUrl.replace(queryParameters: {'world': _worldId.key});

    final aliceWorld = await alice.sdk.resolveWorldLink(link);
    final bobWorld = await bob.sdk.resolveWorldLink(link);
    final a = await alice.user.connectRelay<Map<String, dynamic>>(aliceWorld);
    addTearDown(a.leave);
    final joined = a.onJoin.first;
    final b = await bob.user.connectRelay<Map<String, dynamic>>(bobWorld);
    addTearDown(b.leave);
    expect(await joined, _bobDid);

    // Verify native RelayWorldModule is running on /relay/<worldId>.
    expect(
      realtime.supervisor.world('relay/${_worldId.key}')!.instance.module,
      isA<RelayWorldModule>(),
    );

    final msg = a.onMessage.first;
    await b.broadcast({'move': 'e2e4'});
    final received = await msg;
    expect(received.senderDid, _bobDid);
    expect(received.message, {'move': 'e2e4'});

    // Requesting /wasm/ on a release without room-worker fails with 403 capability_not_enabled.
    final ticket = signer.issue(
      did: _aliceDid,
      hostDid: _worldId.hostDid,
      tid: _worldId.rkey,
    );
    final httpClient = HttpClient();
    addTearDown(() => httpClient.close(force: true));
    final req = await httpClient.getUrl(
      origin.replace(
        path: '/wasm/${_worldId.key}',
        queryParameters: {'ticket': ticket},
      ),
    );
    req.headers
      ..set('Connection', 'Upgrade')
      ..set('Upgrade', 'websocket')
      ..set('Sec-WebSocket-Version', '13')
      ..set('Sec-WebSocket-Key', 'dGhlIHNhbXBsZSBub25jZQ==');
    final res = await req.close();
    final body = jsonDecode(await utf8.decoder.bind(res).join()) as Map<String, dynamic>;
    expect(res.statusCode, 403);
    expect((body['error'] as Map)['code'], 'capability_not_enabled');
  });

  test('ModerationSync syncs realtimeEnabledGames and invokes onRealtimeRevoked when disabled', () async {
    var revision = 1;
    var enabled = <String>[_gameUri];
    final revoked = <String>[];

    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      if (req.uri.path == '/internal/worker/moderation') {
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'revision': revision,
            'blockedDids': const <String>[],
            'blockedGames': const <String>[],
            'approvedDidWeb': const <String>[],
            'realtimeEnabledGames': enabled,
          }),
        );
        await req.response.close();
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    });

    final sync = ModerationSync(
      nodeOrigin: 'http://127.0.0.1:${server.port}',
      internalToken: 'test-token',
      onRealtimeRevoked: (game) async => revoked.add(game),
    );
    addTearDown(sync.close);

    await sync.syncNow();
    expect(sync.isRealtimeEnabled(_gameUri), isTrue);
    expect(revoked, isEmpty);

    // Disable grant on AppView -> next poll clears it and fires onRealtimeRevoked.
    revision = 2;
    enabled = const [];
    await sync.syncNow();
    expect(sync.isRealtimeEnabled(_gameUri), isFalse);
    expect(revoked, [_gameUri]);
  });

  test('WorldModuleRouter loads CID-verified .dphys asset & blob scenes cleanly and supports Physics + Relay concurrently', () async {
    final trimeshFloorVerts = Float32List.fromList([
      -50, 0, -50,
      -50, 0, 50,
      50, 0, 50,
      50, 0, -50,
    ]);
    final trimeshFloorIdx = Uint32List.fromList([0, 1, 2, 0, 2, 3]);
    final prefabSceneBytes = PhysicsScene(
      gravity: Vec3.earthGravity,
      customBodies: const CustomBodyRules(
        maxPerPlayer: 1,
        minExtent: 0.25,
        maxExtent: 1.5,
        minMass: 40.0,
        maxMass: 120.0,
        maxSpeed: 8.0,
        maxImpulse: 400.0,
      ),
      prefabs: const {
        'snowball': PhysicsPrefab(
          shape: SphereShape(radius: 0.15),
          mass: 0.4,
          maxImpulse: 20.0,
          maxPerPlayer: 2,
        ),
      },
      colliders: [
        StaticTrimesh(
          id: 'floor_mesh',
          vertices: trimeshFloorVerts,
          indices: trimeshFloorIdx,
        ),
      ],
      bodies: const [
        PhysicsBody(
          id: 'ball',
          shape: SphereShape(radius: 0.5),
          position: Vec3(3.0, 0.6, 0.0),
          mass: 1.0,
          control: BodyControl.anyone(),
        ),
      ],
    ).toBytes();
    final prefabCid = fileCid(prefabSceneBytes);

    final lowGSceneBytes = const PhysicsScene(
      gravity: Vec3(0.0, -1.62, 0.0),
      customBodies: CustomBodyRules(maxPerPlayer: 1),
    ).toBytes();
    final lowGCid = fileCid(lowGSceneBytes);

    final blobServer = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => blobServer.close(force: true));
    final blobOrigin = 'http://127.0.0.1:${blobServer.port}';
    blobServer.listen((req) async {
      final path = req.uri.path;
      if (path == '/$_publisherDid' || path == '/$_aliceDid') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'id': path.substring(1),
            'service': [
              {
                'id': '#atproto_pds',
                'type': 'AtprotoPersonalDataServer',
                'serviceEndpoint': blobOrigin,
              },
            ],
          }));
        await req.response.close();
        return;
      }
      if (path == '/xrpc/com.atproto.sync.getBlob') {
        final cid = req.uri.queryParameters['cid'];
        if (cid == prefabCid || cid == lowGCid) {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.binary
            ..add(cid == prefabCid ? prefabSceneBytes : lowGSceneBytes);
          await req.response.close();
          return;
        }
      }
      req.response.statusCode = 404;
      await req.response.close();
    });

    final moduleLoader = PdsWasmModuleLoader(
      defaultPdsOrigin: blobOrigin,
      plcDirectoryUrl: blobOrigin,
      allowPrivateNetwork: true,
    );
    addTearDown(moduleLoader.close);

    var allowCustomScenes = false;
    final host = WasmHost('/nonexistent-wasm-host-must-not-be-invoked');
    final wasmFactory = WasmAuthorityFactory(
      host: host,
      loadModule: (_) async => throw StateError('Wasm must not be loaded for physics/relay channels'),
    );
    final router = WorldModuleRouter(
      wasmFactory: wasmFactory,
      physicsBackendFactory: React3dPhysicsBackend.new,
      physicsMaxInboundMessagesPerSecond: 120,
      loadPhysicsScene: moduleLoader.loadPhysicsScene,
      resolveRelease: (_) async => ResolvedGameRelease(
        scope: 'g/$_publisherDid/3k2a222222222',
        physics: ResolvedPhysicsCapability(allowCustomScenes: allowCustomScenes),
        storageDid: _publisherDid,
        storagePds: Uri.parse(blobOrigin),
        fileCids: {'scenes/courtyard.dphys': prefabCid},
      ),
    );

    // 1. World records no longer carry physics scene pointers.
    final customWorldId = const WorldId(_aliceDid, '3k2a666666666');
    final customRecord = WorldRecordData(
      gameUri: _gameUri,
      listed: true,
      hosting: WorldHosting.managed,
      capacity: 4,
      createdAt: DateTime.now().toUtc(),
    ).toJson();

    // 2. Publisher prefab AssetPhysicsScene succeeds in memory on connectPhysics.
    final record = WorldRecordData(
      gameUri: _gameUri,
      listed: true,
      hosting: WorldHosting.managed,
      capacity: 4,
      createdAt: DateTime.now().toUtc(),
      config: const {'map': 'courtyard'},
    ).toJson();

    final signer = PlayTicketSigner('local-physics-router-test-key');
    final realtime = RealtimeServer(
      worldBuilder: router.build,
      playTicketSigner: signer,
      fetchWorldRecord: (did, key) async =>
          key == customWorldId.rkey ? customRecord : record,
      maxWorldsPerDid: 2,
      maxWorldsPerGame: 2,
    );
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen(realtime.handle);
    addTearDown(() async {
      await server.close(force: true);
      await realtime.close();
    });

    final origin = Uri.parse('http://127.0.0.1:${server.port}');
    final playUrl = Uri.https('play.example.com', '/g/courtyard');

    final reads = MockClient((request) async {
      final isCustom = request.url.queryParameters['rkey'] == customWorldId.rkey;
      final body = request.url.host == 'plc.directory'
          ? {
              'id': _aliceDid,
              'service': [
                {
                  'id': '#atproto_pds',
                  'type': 'AtprotoPersonalDataServer',
                  'serviceEndpoint': 'https://pds.example.com',
                },
              ],
            }
          : {
              'uri': (isCustom ? customWorldId : _worldId).atUri,
              'cid': 'current',
              'value': isCustom ? customRecord : record,
            };
      return http.Response(jsonEncode(body), 200);
    });

    final sdk = Devolve(
      game: _gameUri,
      appView: origin,
      realtimeOrigin: origin,
      playUrl: playUrl,
      publicClient: reads,
      ticketProvider: (id) async =>
          signer.issue(did: _aliceDid, hostDid: id.hostDid, tid: id.rkey),
    );
    final alice = sdk.attachSession(
      PlayerSession.authorized(
        did: _aliceDid,
        pdsUrl: Uri.https('pds.example.com'),
        client: reads,
      ),
    );

    final customWorld = await sdk.resolveWorldLink(
      playUrl.replace(queryParameters: {'world': customWorldId.key}),
    );
    final customSource = BlobPhysicsScene(did: _aliceDid, cid: lowGCid);

    // Verify BlobPhysicsScene is rejected with forbidden when allowCustomScenes=false.
    final customPhysics = await alice.connectPhysics(customWorld);
    addTearDown(customPhysics.leave);
    expect(customPhysics.scene, isNull);
    await expectLater(
      customPhysics.loadScene(customSource),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('forbidden'),
        ),
      ),
    );

    // Now enable allowCustomScenes and load customSource in memory!
    allowCustomScenes = true;
    await customPhysics.loadScene(customSource);
    expect(customPhysics.scene, customSource);
    expect(await customPhysics.onScene.first, customSource);
    final lowGModule = realtime.supervisor
        .world('physics/${customWorldId.key}')!
        .instance
        .module as PhysicsWorldModule;
    expect(lowGModule.gravity, const Vec3(0.0, -1.62, 0.0));

    // Open BOTH managed 20 Hz 3D physics (/physics/...) AND stock relay (/relay/...)
    // on the courtyard prefab World simultaneously.
    final link = playUrl.replace(queryParameters: {'world': _worldId.key});
    final world = await sdk.resolveWorldLink(link);
    const courtyardSource = PhysicsSceneSource.asset('scenes/courtyard.dphys');
    final physics = await alice.connectPhysics(world);
    addTearDown(physics.leave);
    expect(physics.scene, isNull);
    await physics.loadScene(courtyardSource);
    expect(physics.scene, courtyardSource);

    // Alice spawns her custom capsule (validated by CustomBodyRules) + a prefab snowball.
    await physics.addBody(
      id: 'avatar_alice',
      shape: const CapsuleShape(radius: 0.4, height: 1.8),
      position: const Vec3(0.0, 1.0, 0.0),
      mass: 65.0,
      friction: 0.0,
      lockRotation: true,
      maxSpeed: 8.0,
    );
    await physics.spawnPrefab(
      'snowball',
      id: 'snow_1',
      position: const Vec3(-1.0, 1.0, 0.0),
      impulse: const Vec3(0.0, 0.0, 5.0),
    );
    await physics.applyImpulse('ball', const Vec3(0.0, 0.0, 8.0));

    final relay = await alice.connectRelay<Map<String, dynamic>>(world);
    addTearDown(relay.leave);

    final physicsWorld = realtime.supervisor.world(
      'physics/${_worldId.key}',
    )!;
    final relayWorld = realtime.supervisor.world('relay/${_worldId.key}')!;
    expect(physicsWorld.instance.module, isA<PhysicsWorldModule>());
    expect(physicsWorld.instance.simulationHz, 20);
    expect(relayWorld.instance.module, isA<RelayWorldModule>());
    expect(physicsWorld.worldId, _worldId.key);
    expect(relayWorld.worldId, _worldId.key);

    final sampledAt = DateTime.utc(2026, 1, 1);
    final sampler =
        RuntimeSampler(supervisor: realtime.supervisor, now: () => sampledAt)
          ..setDayKeys({
            runtimeDay(sampledAt): base64Encode(List.filled(32, 0)),
          })
          ..attach();
    final sample = sampler.takeSnapshots(sampledAt).single;
    expect(sample['accounts'], hasLength(1));
    expect(
      sample['worlds'],
      unorderedEquals([
        allOf(containsPair('capacity', 4), containsPair('connected', 1)),
        allOf(containsPair('capacity', 8), containsPair('connected', 2)),
      ]),
    );

    await physics.onSnapshot.first.timeout(const Duration(seconds: 3));
    await physics.setForce('avatar_alice', const Vec3(1200.0, 0.0, 0.0));

    final moved = await physics.onSnapshot
        .firstWhere(
          (snap) =>
              (snap.bodies['avatar_alice']?.x ?? 0) > 0.5 &&
              (snap.bodies['ball']?.z ?? 0) > 0.5 &&
              (snap.bodies['snow_1']?.z ?? 0) > 0.5,
        )
        .timeout(const Duration(seconds: 3));
    expect(moved.bodies['avatar_alice']!.x, greaterThan(0.5));
    expect(moved.bodies['ball']!.z, greaterThan(0.5));
    expect(physics.sampleBodies()['avatar_alice']!.x, greaterThan(0.0));
    expect(physics.sampleBodies()['ball']!.z, greaterThan(0.0));

    // Stock relay channel on the same World tracks participants with zero state.
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(relay.participants, [_aliceDid]);
    await relay.broadcast({'emote': 'wave'});

    // Rotate scene in memory (zero PDS writes), verify idempotent duplicate
    // loadScene does not re-emit, and verify onScene replays courtyardSource
    // first then emits customSource.
    final seenScenes = <PhysicsSceneSource>[];
    final sceneSub = physics.onScene.listen(seenScenes.add);
    addTearDown(sceneSub.cancel);
    await Future<void>.delayed(Duration.zero);
    await physics.loadScene(customSource);
    await physics.loadScene(customSource);
    expect(physics.scene, customSource);
    expect(
      (physicsWorld.instance.module as PhysicsWorldModule).gravity,
      const Vec3(0.0, -1.62, 0.0),
    );
    await Future<void>.delayed(Duration.zero);
    expect(seenScenes, [courtyardSource, customSource]);

    final raw = await WebSocket.connect(
      origin
          .replace(
            scheme: 'ws',
            path: '/physics/${_worldId.key}',
            queryParameters: {
              'ticket': signer.issue(
                did: _bobDid,
                hostDid: _worldId.hostDid,
                tid: _worldId.rkey,
              ),
            },
          )
          .toString(),
    );
    raw.listen((_) {});
    addTearDown(raw.close);
    for (var i = 0; i < 70; i++) {
      raw.add('{}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(raw.readyState, WebSocket.open);
    for (var i = 70; i < 121; i++) {
      raw.add('{}');
    }
    await raw.done.timeout(const Duration(seconds: 2));
    expect(raw.closeCode, 1008);
  });
}
