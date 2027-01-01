import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_realtime/devolve_realtime.dart';
import 'package:test/test.dart';

void main() {
  group('RelayWorldModule (native Dart stock relay)', () {
    test('enforces opt-in DID-stamped broadcasts, direct messages, join-order roster, and legacy binary', () async {
      final instance = WorldInstance(
        RelayWorldModule(capacity: 4),
        simulationHz: 10,
      );
      addTearDown(instance.close);

      final alicePair = MemoryTransportPair();
      final bobPair = MemoryTransportPair();
      final carolPair = MemoryTransportPair();
      final aliceFrames = <Uint8List>[];
      final bobFrames = <Uint8List>[];
      final carolFrames = <Uint8List>[];
      alicePair.a.messages.listen(aliceFrames.add);
      bobPair.a.messages.listen(bobFrames.add);
      carolPair.a.messages.listen(carolFrames.add);

      await instance.runTransport(alicePair.b, identity: 'did:plc:alice');
      await instance.runTransport(bobPair.b, identity: 'did:plc:bob');
      await Future<void>.delayed(Duration.zero);

      // Presence roster lists connected DIDs in join order with zero player state.
      final snap =
          jsonDecode(utf8.decode(bobFrames.last)) as Map<String, dynamic>;
      expect(snap, {
        'participants': ['did:plc:alice', 'did:plc:bob'],
      });

      // Before opt-in, authenticated broadcasts are dropped.
      aliceFrames.clear();
      bobFrames.clear();
      alicePair.a.send(Uint8List.fromList([0xff, 1, 2, 3]));
      await Future<void>.delayed(Duration.zero);
      expect(bobFrames, isEmpty);

      // Opt-in echoes caller's server-verified DID privately.
      alicePair.a.send(Uint8List.fromList([0xff]));
      bobPair.a.send(Uint8List.fromList([0xff]));
      await Future<void>.delayed(Duration.zero);
      expect(aliceFrames.single[0], 0xff);
      final aliceDidLen = (aliceFrames.single[1] << 8) + aliceFrames.single[2];
      expect(
        utf8.decode(aliceFrames.single.sublist(3, 3 + aliceDidLen)),
        'did:plc:alice',
      );
      expect(aliceFrames.single.length, 3 + aliceDidLen);

      // Authenticated broadcast reaches Bob stamped with Alice's DID, not Alice.
      aliceFrames.clear();
      bobFrames.clear();
      alicePair.a.send(Uint8List.fromList([0xff, ...utf8.encode('e2e4')]));
      await Future<void>.delayed(Duration.zero);
      expect(aliceFrames, isEmpty);
      expect(bobFrames, hasLength(1));
      final frame = bobFrames.single;
      final senderLen = (frame[1] << 8) + frame[2];
      expect(utf8.decode(frame.sublist(3, 3 + senderLen)), 'did:plc:alice');
      expect(utf8.decode(frame.sublist(3 + senderLen)), 'e2e4');

      // Oversized authenticated payload (> 1023 bytes) is dropped.
      bobFrames.clear();
      alicePair.a.send(Uint8List.fromList([0xff, ...List.filled(1024, 0x41)]));
      await Future<void>.delayed(Duration.zero);
      expect(bobFrames, isEmpty);

      // Carol joins and opts in; Alice whispers directly to Carol via 0xfe,
      // and Bob does not receive it.
      await instance.runTransport(carolPair.b, identity: 'did:plc:carol');
      carolPair.a.send(Uint8List.fromList([0xff]));
      await Future<void>.delayed(Duration.zero);
      aliceFrames.clear();
      bobFrames.clear();
      carolFrames.clear();

      final targetBytes = utf8.encode('did:plc:carol');
      alicePair.a.send(
        Uint8List.fromList([
          0xfe,
          (targetBytes.length >> 8) & 0xff,
          targetBytes.length & 0xff,
          ...targetBytes,
          ...utf8.encode('welcome_state'),
        ]),
      );
      await Future<void>.delayed(Duration.zero);
      expect(bobFrames, isEmpty);
      expect(carolFrames, hasLength(1));
      final direct = carolFrames.single;
      expect(direct[0], 0xfe);
      final directSenderLen = (direct[1] << 8) + direct[2];
      expect(
        utf8.decode(direct.sublist(3, 3 + directSenderLen)),
        'did:plc:alice',
      );
      expect(utf8.decode(direct.sublist(3 + directSenderLen)), 'welcome_state');

      // Legacy 0x00 binary broadcast inserts slot number and excludes sender.
      aliceFrames.clear();
      bobFrames.clear();
      carolFrames.clear();
      alicePair.a.send(Uint8List.fromList([0x00, 0xAA, 0xBB]));
      await Future<void>.delayed(Duration.zero);
      expect(aliceFrames, isEmpty);
      expect(bobFrames.single, [1, 0xAA, 0xBB]);
      expect(carolFrames.single, [1, 0xAA, 0xBB]);

      // When Alice (slot 1) leaves cleanly and Dave joins (taking slot 1),
      // participants remains ordered by join time: Bob, Carol, Dave.
      await alicePair.a.close(1000, 'bye');
      final davePair = MemoryTransportPair();
      final daveFrames = <Uint8List>[];
      davePair.a.messages.listen(daveFrames.add);
      await instance.runTransport(davePair.b, identity: 'did:plc:dave');
      await Future<void>.delayed(Duration.zero);
      final rosterAfterSlotReuse =
          jsonDecode(utf8.decode(daveFrames.last)) as Map<String, dynamic>;
      expect(rosterAfterSlotReuse, {
        'participants': ['did:plc:bob', 'did:plc:carol', 'did:plc:dave'],
      });
    });
  });

  group('WorldInstance Free Tier rate limits', () {
    test('closes socket when inbound message or byte rate is exceeded', () async {
      final instance = WorldInstance(
        RelayWorldModule(capacity: 4),
        simulationHz: 10,
        maxInboundMessagesPerSecond: 3,
        maxInboundBytesPerSecond: 100,
      );
      addTearDown(instance.close);

      final p1 = MemoryTransportPair();
      await instance.runTransport(p1.b, identity: 'did:plc:fast');
      for (var i = 0; i < 4; i++) {
        p1.a.send(Uint8List.fromList([0x00, i]));
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(p1.a.open, isFalse);
      expect(p1.a.closeCode, 1008);

      final p2 = MemoryTransportPair();
      await instance.runTransport(p2.b, identity: 'did:plc:heavy');
      p2.a.send(Uint8List(120));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(p2.a.open, isFalse);
      expect(p2.a.closeCode, 1008);
    });

    test('caps outbound fan-out bytes per second per World', () async {
      final instance = WorldInstance(
        RelayWorldModule(capacity: 4),
        simulationHz: 10,
        maxOutboundFanoutBytesPerSecond: 500,
      );
      addTearDown(instance.close);

      final p1 = MemoryTransportPair();
      final p2 = MemoryTransportPair();
      final received = <Uint8List>[];
      p2.a.messages.listen(received.add);
      await instance.runTransport(p1.b, identity: 'did:plc:one');
      await instance.runTransport(p2.b, identity: 'did:plc:two');
      await Future<void>.delayed(Duration.zero);
      received.clear();

      // Send 3 x 200-byte frames; at most 2 fit inside the 500 B/s fan-out cap.
      for (var i = 0; i < 3; i++) {
        p1.a.send(Uint8List.fromList([0x00, ...List.filled(200, i)]));
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(received.length, lessThanOrEqualTo(2));
    });
  });

  group('RealtimeServer Free Tier opt-in gating & quotas', () {
    const pubDid = 'did:plc:publisher11111111111111';
    const playerDid = 'did:plc:player11111111111111111';
    const gameUri = 'at://$pubDid/gg.devolve.game.catalog/3k2a222222222';
    const rkeys = [
      '3k2a22222222a',
      '3k2a22222222b',
      '3k2a22222222c',
      '3k2a22222222d',
      '3k2a22222222e',
    ];

    Future<int> upgradeStatus(Uri wsUri) async {
      final client = HttpClient();
      try {
        final httpUri = wsUri.replace(scheme: 'http');
        final req = await client.openUrl('GET', httpUri);
        req.headers.set('Connection', 'Upgrade');
        req.headers.set('Upgrade', 'websocket');
        req.headers.set('Sec-WebSocket-Version', '13');
        req.headers.set('Sec-WebSocket-Key', 'dGhlIHNhbXBsZSBub25jZQ==');
        final res = await req.close();
        await res.drain<void>();
        return res.statusCode;
      } finally {
        client.close(force: true);
      }
    }

    test(
      'pending rooms retain quotas and cannot return after revocation',
      () async {
        final started = Completer<void>(), resume = Completer<void>();
        final runtime = RealtimeServer(
          requirePlayTicket: false,
          maxWorldsPerGame: 1,
          fetchWorldRecord: (_, _) async => {'game': gameUri, 'capacity': 2},
          worldBuilder: (key, config) async {
            if (!started.isCompleted) started.complete();
            await resume.future;
            return (
              instance: WorldInstance(
                RelayWorldModule(capacity: 2),
                simulationHz: 10,
                worldKey: key,
              ),
              destroyOnIdle: true,
              onDispose: null,
            );
          },
        );
        final server = await HttpServer.bind('127.0.0.1', 0);
        server.listen(runtime.handle);
        addTearDown(() async {
          await server.close(force: true);
          await runtime.close();
        });
        Uri target(int index) => Uri.parse(
          'ws://127.0.0.1:${server.port}/relay/$playerDid/${rkeys[index]}',
        );
        final first = upgradeStatus(target(0));
        await started.future;
        expect(await upgradeStatus(target(1)), 429);
        await runtime.destroyWorldsForGame(gameUri);
        resume.complete();
        expect(await first, 403);
        expect(runtime.supervisor.worlds, isEmpty);
      },
    );

    test('enforces realtime_not_enabled, official vs player quotas, capacity cap, and daily egress reset', () async {
      var grantEnabled = false;
      var nowUtc = DateTime.utc(2026, 12, 14, 23, 59, 0);

      final realtime = RealtimeServer(
        requirePlayTicket: false,
        requireRealtimeGrant: true,
        isRealtimeEnabled: (g) => grantEnabled && g == gameUri,
        maxWorldCapacity: 16,
        maxWorldsPerDid: 2,
        maxWorldsPerGame: 4,
        maxDailyGameEgressBytes: 300,
        clock: () => nowUtc,
        fetchWorldRecord: (hostDid, rkey) async => {
          'game': gameUri,
          'capacity': 64, // Should be clamped to Free Tier maxWorldCapacity=16.
          'listed': true,
          'status': 'active',
        },
        worldBuilder: (key, config) => (
          instance: WorldInstance(
            RelayWorldModule(capacity: config['capacity'] as int),
            simulationHz: 10,
            worldKey: key,
          ),
          destroyOnIdle: true,
          onDispose: null,
        ),
      );
      final server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((req) async {
        if (!await realtime.handle(req)) {
          req.response.statusCode = 404;
          await req.response.close();
        }
      });
      addTearDown(() async {
        await server.close(force: true);
        await realtime.close();
      });

      Uri wsFor(String hostDid, String rkey) =>
          Uri.parse('ws://127.0.0.1:${server.port}/play/$hostDid/$rkey');

      // 1. Ungranted game is rejected with HTTP 403 realtime_not_enabled.
      expect(await upgradeStatus(wsFor(pubDid, rkeys[0])), 403);

      // 2. Enable grant: official publisher Worlds (hostDid == pubDid) bypass
      //    maxWorldsPerDid (2) and draw from maxWorldsPerGame (4) instead!
      grantEnabled = true;
      final officialSockets = <WebSocket>[];
      for (var i = 0; i < 4; i++) {
        final ws = await WebSocket.connect(wsFor(pubDid, rkeys[i]).toString());
        officialSockets.add(ws);
        addTearDown(ws.close);
      }
      expect(
        realtime.supervisor.world('$pubDid/${rkeys[0]}')!.capacity,
        16,
        reason: 'Free tier clamps World capacity to 16',
      );
      // 5th official World exceeds maxWorldsPerGame (4) -> 429.
      expect(await upgradeStatus(wsFor(pubDid, rkeys[4])), 429);

      for (final ws in officialSockets) {
        await ws.close();
      }
      await realtime.destroyWorldsForGame(gameUri);

      // 3. Non-publisher player DID is still limited to maxWorldsPerDid (2).
      final pws1 = await WebSocket.connect(wsFor(playerDid, rkeys[0]).toString());
      final pws2 = await WebSocket.connect(wsFor(playerDid, rkeys[1]).toString());
      addTearDown(pws1.close);
      addTearDown(pws2.close);
      expect(await upgradeStatus(wsFor(playerDid, rkeys[2])), 429);

      // 4. Exceeding maxDailyGameEgressBytes (300) trips daily_quota_exceeded (429).
      final secondInRoom = await WebSocket.connect(
        wsFor(playerDid, rkeys[0]).toString(),
      );
      addTearDown(secondInRoom.close);
      pws1.add(Uint8List.fromList([0x00, ...List.filled(350, 0x55)]));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(await upgradeStatus(wsFor(playerDid, rkeys[3])), 429);

      // 5. Rolling past 00:00 UTC resets the daily egress budget automatically.
      nowUtc = DateTime.utc(2026, 12, 15, 0, 0, 1);
      final afterMidnight = await WebSocket.connect(
        wsFor(playerDid, rkeys[3]).toString(),
      );
      addTearDown(afterMidnight.close);
      expect(afterMidnight.readyState, WebSocket.open);
    });
  });
}
