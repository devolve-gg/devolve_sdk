// Runtime analytics sampling: what an enrolled runtime reports about the
// peers connected to the Worlds it hosts. Socket-free — every peer is an
// in-memory transport, every clock is injected.
import 'dart:convert';
import 'dart:typed_data';

import 'package:devolve_realtime/devolve_realtime.dart';
import 'package:devolve_realtime/src/runtime_sampler.dart'
    show runtimeSampleSeconds, validRuntimeBoot;
import 'package:test/test.dart';

class _TestAuthority implements WorldModule {
  _TestAuthority({this.capacity = 8});

  @override
  final int capacity;
  @override
  int tick = 0;
  @override
  double elapsed = 0;

  @override
  void attachSink(WorldSink sink) {}
  @override
  void onJoin(int slot, String peerId) {}
  @override
  void onReconnect(int slot) {}
  @override
  void onDisconnect(int slot) {}
  @override
  void onLeave(int slot) {}
  @override
  void onInput(int slot, Uint8List bytes) {}
  @override
  void update(double seconds) {
    elapsed += seconds;
    tick++;
  }

  @override
  void dispose() {}
}

WorldSupervisor _supervisor({int capacity = 8}) => WorldSupervisor(
  worldBuilder: (worldKey, config) => (
    instance: WorldInstance(
      _TestAuthority(capacity: (config['capacity'] as int?) ?? capacity),
      worldKey: worldKey,
      resumeGrace: const Duration(seconds: 30),
    ),
    destroyOnIdle: false,
    onDispose: null,
  ),
);

String _key([int fill = 0]) => base64Encode(List.filled(32, fill));

void main() {
  group('sampler constants and alignment', () {
    test('runtimeDay formats UTC days', () {
      expect(runtimeDay(DateTime.utc(2026, 1, 2, 23, 59)), '2026-01-02');
      // A local time is converted to UTC before formatting.
      expect(
        runtimeDay(DateTime.parse('2026-01-03T00:30:00+02:00')),
        '2026-01-02',
      );
    });

    test('nextRuntimeSampleBoundary lands on an aligned 15-second mark', () {
      final at = DateTime.utc(2026, 1, 2, 3, 4, 5, 120);
      final next = nextRuntimeSampleBoundary(at);
      expect(next, DateTime.utc(2026, 1, 2, 3, 4, 15));
      expect(next.millisecondsSinceEpoch % (runtimeSampleSeconds * 1000), 0);
      // Already aligned stays put.
      expect(nextRuntimeSampleBoundary(next), next);
    });
  });

  group('RuntimeSampler', () {
    late WorldSupervisor sup;
    late DateTime now;
    late RuntimeSampler sampler;

    setUp(() {
      now = DateTime.utc(2026, 1, 2, 12);
      sup = _supervisor();
      sampler = RuntimeSampler(supervisor: sup, now: () => now);
    });

    tearDown(() => sup.close());

    Map<String, Object?> snapshot() => sampler.takeSnapshots(now).single;

    test('no secret for the day: no snapshot, observations are held', () async {
      final world = await sup.createWorldAsync(
        config: {'capacity': 4},
        worldId: 'did:plc:host/3k2a777777777',
        game: 'at://did:plc:host/gg.devolve.game.catalog/3k2a222222222',
      );
      sampler.attach();
      final pair = MemoryTransportPair();
      await sup.attach(world.key, pair.b, identity: 'did:plc:alice');

      expect(sampler.hasKeyFor('2026-01-02'), isFalse);
      expect(sampler.takeSnapshots(now), isEmpty);
      expect(sampler.sequence, 0);

      // Once the day's secret arrives the held observation is emitted as a
      // delta, so the visit is not lost.
      sampler.setDayKeys({'2026-01-02': _key(1)});
      expect(sampler.hasKeyFor('2026-01-02'), isTrue);
      final sample = snapshot();
      expect(sample['seq'], 1);
      expect(sample['day'], '2026-01-02');
      expect(sample['accounts'], hasLength(1));
      expect(sample['seen'], hasLength(1));
      expect(sample['used'], hasLength(1));
      await pair.a.close(1000, 'bye');
    });

    test('names the game each used World was serving', () async {
      const game = 'at://did:plc:host/gg.devolve.game.catalog/3k2a222222222';
      final world = await sup.createWorldAsync(
        config: {'capacity': 4},
        worldId: 'did:plc:host/3k2a777777777',
        game: game,
      );
      sampler.attach();
      sampler.setDayKeys({'2026-01-02': _key(1)});
      final pair = MemoryTransportPair();
      await sup.attach(world.key, pair.b, identity: 'did:plc:alice');

      final sample = snapshot();
      final used = (sample['used'] as List).cast<String>();
      final usedGames = sample['usedGames'] as Map;
      expect(used, hasLength(1));
      // The used World is keyed by its derived key, and that key names the
      // game it was serving.
      expect(usedGames[used.single], game);
      await pair.a.close(1000, 'bye');
    });

    test('a World with no game is used but not attributed', () async {
      final world = await sup.createWorldAsync(
        config: {'capacity': 4},
        worldId: 'did:plc:host/3k2a777777777',
      );
      sampler.attach();
      sampler.setDayKeys({'2026-01-02': _key(1)});
      final pair = MemoryTransportPair();
      await sup.attach(world.key, pair.b, identity: 'did:plc:alice');

      final sample = snapshot();
      expect(sample['used'], hasLength(1));
      // No game to name, so the field is absent rather than carrying nulls.
      expect(sample.containsKey('usedGames'), isFalse);
      await pair.a.close(1000, 'bye');
    });

    test(
      'a World destroyed between samples still carries its game to the delta',
      () async {
        const game = 'at://did:plc:host/gg.devolve.game.catalog/3k2a222222222';
        final world = await sup.createWorldAsync(
          config: {'capacity': 4},
          worldId: 'did:plc:host/3k2a777777777',
          game: game,
        );
        sampler.attach();
        sampler.setDayKeys({'2026-01-02': _key(1)});
        final pair = MemoryTransportPair();
        await sup.attach(world.key, pair.b, identity: 'did:plc:alice');
        // Gone before the sample is taken, so its game cannot be read from
        // the live Worlds — it has to have been captured at observation.
        await sup.destroy(world.key);

        final sample = snapshot();
        final used = (sample['used'] as List).cast<String>();
        final usedGames = sample['usedGames'] as Map;
        expect(sample['worlds'], isEmpty);
        expect(used, hasLength(1));
        expect(usedGames[used.single], game);
      },
    );

    test('attributes connected accounts to the game they are in', () async {
      const game = 'at://did:plc:host/gg.devolve.game.catalog/3k2a222222222';
      final world = await sup.createWorldAsync(
        config: {'capacity': 4},
        worldId: 'did:plc:host/3k2a777777777',
        game: game,
      );
      sampler.attach();
      sampler.setDayKeys({'2026-01-02': _key(1)});
      final pair = MemoryTransportPair();
      await sup.attach(world.key, pair.b, identity: 'did:plc:alice');

      final sample = snapshot();
      final accountGames = sample['accountGames'] as Map;
      final inGame = accountGames[game] as Map;
      expect(inGame['connected'], hasLength(1));
      expect(sample['accounts'], hasLength(1));
      // The per-game key is the same derived key as the flat list.
      expect(inGame['connected'], sample['accounts']);
      await pair.a.close(1000, 'bye');
    });

    test('an account in two games appears in both, once each', () async {
      const gameA = 'at://did:plc:host/gg.devolve.game.catalog/3k2a222222222';
      const gameB = 'at://did:plc:host/gg.devolve.game.catalog/3k2b222222222';
      final worldA = await sup.createWorldAsync(
        config: {'capacity': 4},
        worldId: 'did:plc:host/3k2a777777777',
        game: gameA,
      );
      final worldB = await sup.createWorldAsync(
        config: {'capacity': 4},
        worldId: 'did:plc:host/3k2b777777777',
        game: gameB,
      );
      sampler.attach();
      sampler.setDayKeys({'2026-01-02': _key(1)});
      final pairA = MemoryTransportPair();
      final pairB = MemoryTransportPair();
      await sup.attach(worldA.key, pairA.b, identity: 'did:plc:alice');
      await sup.attach(worldB.key, pairB.b, identity: 'did:plc:alice');

      final sample = snapshot();
      // One account installation-wide, present in both games.
      expect(sample['accounts'], hasLength(1));
      final accountGames = sample['accountGames'] as Map;
      expect((accountGames[gameA] as Map)['connected'], hasLength(1));
      expect((accountGames[gameB] as Map)['connected'], hasLength(1));
      await pairA.a.close(1000, 'bye');
      await pairB.a.close(1000, 'bye');
    });

    test('an account in a World with no game is not attributed', () async {
      final world = await sup.createWorldAsync(
        config: {'capacity': 4},
        worldId: 'did:plc:host/3k2a777777777',
      );
      sampler.attach();
      sampler.setDayKeys({'2026-01-02': _key(1)});
      final pair = MemoryTransportPair();
      await sup.attach(world.key, pair.b, identity: 'did:plc:alice');

      final sample = snapshot();
      expect(sample['accounts'], hasLength(1));
      expect(sample.containsKey('accountGames'), isFalse);
      await pair.a.close(1000, 'bye');
    });

    test('a short visit between samples is attributed to its game', () async {
      const game = 'at://did:plc:host/gg.devolve.game.catalog/3k2a222222222';
      final world = await sup.createWorldAsync(
        config: {'capacity': 4},
        worldId: 'did:plc:host/3k2a777777777',
        game: game,
      );
      sampler.attach();
      sampler.setDayKeys({'2026-01-02': _key(1)});
      final pair = MemoryTransportPair();
      await sup.attach(world.key, pair.b, identity: 'did:plc:alice');
      // Gone before the sample: the account is only in the delta.
      await pair.a.close(1000, 'bye');

      final sample = snapshot();
      expect(sample['seen'], hasLength(1));
      final inGame = (sample['accountGames'] as Map)[game] as Map;
      expect(inGame['seen'], sample['seen']);
      expect(inGame['connected'], isEmpty);
    });

    test('counts connected peers and reservations separately', () async {
      final world = await sup.createWorldAsync(
        config: {'capacity': 4},
        worldId: 'did:plc:host/3k2a777777777',
      );
      sampler.attach();
      final alice = MemoryTransportPair();
      final bob = MemoryTransportPair();
      await sup.attach(world.key, alice.b, identity: 'did:plc:alice');
      await sup.attach(world.key, bob.b, identity: 'did:plc:bob');
      sampler.setDayKeys({'2026-01-02': _key(1)});

      var sample = snapshot();
      expect(sample['connected'], 2);
      expect(sample['reserved'], 0);
      expect(sample['capacity'], 4);
      expect(sample['accounts'], hasLength(2));
      final worlds = sample['worlds'] as List;
      expect(worlds, hasLength(1));
      expect(worlds.single, {
        'id': isA<String>(),
        'connected': 2,
        'reserved': 0,
        'capacity': 4,
      });
      expect((worlds.single as Map).containsKey('game'), isFalse);

      // Bob loses his transport without a clean 1000 close: his seat is kept
      // through the resume grace as a reservation. It counts as reserved,
      // never as connected or occupied.
      await bob.a.close(1011, 'dropped');
      sample = snapshot();
      expect(sample['connected'], 1);
      expect(sample['reserved'], 1);
      expect(sample['accounts'], hasLength(1));
      final after = (sample['worlds'] as List).single as Map;
      expect(after['connected'], 1);
      expect(after['reserved'], 1);

      await alice.a.close(1000, 'bye');
      sample = snapshot();
      expect(sample['connected'], 0);
      // The reservation remains until the grace expires.
      expect(sample['reserved'], 1);
      expect(sample['accounts'], isEmpty);
      // An empty sample is a real zero: worlds stay listed.
      expect(sample['worlds'], hasLength(1));
    });

    test(
      'one account in two Worlds counts once; World keys dedupe by worldId',
      () async {
        final a = await sup.createWorldAsync(
          config: {'capacity': 4},
          worldKey: 'relay/did:plc:host/3k2a777777777',
          worldId: 'did:plc:host/3k2a777777777',
          game: 'at://did:plc:host/gg.devolve.game.catalog/3k2a222222222',
        );
        final b = await sup.createWorldAsync(
          config: {'capacity': 8},
          worldKey: 'physics/did:plc:host/3k2a777777777',
          worldId: 'did:plc:host/3k2a777777777',
        );
        sampler.attach();
        final aliceA = MemoryTransportPair();
        final aliceB = MemoryTransportPair();
        await sup.attach(a.key, aliceA.b, identity: 'did:plc:alice');
        await sup.attach(b.key, aliceB.b, identity: 'did:plc:alice');
        sampler.setDayKeys({'2026-01-02': _key(7)});

        final sample = snapshot();
        expect(sample['connected'], 2);
        expect(sample['capacity'], 12);
        // One account key for Alice, even though she is in two Worlds.
        expect(sample['accounts'], hasLength(1));
        // Both supervisor entries are the same canonical World, so the world
        // list has one entry with their counts summed.
        final worlds = (sample['worlds'] as List).cast<Map<String, Object?>>();
        expect(worlds, hasLength(1));
        expect(worlds.single['connected'], 2);
        expect(worlds.single['capacity'], 12);
        expect(worlds.single['game'], isNotNull);

        await aliceA.a.close(1000, 'bye');
        await aliceB.a.close(1000, 'bye');
      },
    );

    test(
      'short visits are carried by join/detach into the day deltas',
      () async {
        final world = await sup.createWorldAsync(
          config: {'capacity': 4},
          worldId: 'did:plc:host/3k2a777777777',
        );
        sampler.attach();
        sampler.setDayKeys({'2026-01-02': _key(1)});

        // Carol joins and leaves cleanly before the next sample.
        final carol = MemoryTransportPair();
        await sup.attach(world.key, carol.b, identity: 'did:plc:carol');
        await carol.a.close(1000, 'bye');

        final sample = snapshot();
        expect(sample['connected'], 0);
        // Gone from the live set, still counted for the day.
        expect(sample['accounts'], isEmpty);
        expect(sample['seen'], hasLength(1));
        expect(sample['used'], hasLength(1));
      },
    );

    test(
      'keys are domain-separated HMACs stable within a day and change with the secret',
      () async {
        final world = await sup.createWorldAsync(
          config: {'capacity': 4},
          worldId: 'did:plc:alice', // same string as the account below
        );
        sampler.attach();
        final pair = MemoryTransportPair();
        await sup.attach(world.key, pair.b, identity: 'did:plc:alice');
        sampler.setDayKeys({'2026-01-02': _key(1)});

        final sample = snapshot();
        final account = (sample['accounts'] as List).single as String;
        final worldKey =
            ((sample['worlds'] as List).single as Map)['id'] as String;
        expect(account, matches(r'^[0-9a-f]{32}$'));
        expect(worldKey, matches(r'^[0-9a-f]{32}$'));
        // Same input string, different domain: never the same key.
        expect(account, isNot(worldKey));
        // Nothing that looks like the raw identity leaves the sampler.
        expect(account, isNot(contains('did:')));
        expect(worldKey, isNot(contains('did:')));

        // Same day, same secret: the key is stable across samples.
        expect(snapshot()['accounts'], [account]);

        // A different secret for a different day gives a different key. Moving
        // to the next day also closes the old day, so take the last snapshot.
        sampler.setDayKeys({'2026-01-03': _key(2)});
        now = DateTime.utc(2026, 1, 3, 12);
        final next = sampler.takeSnapshots(now).last;
        expect(next['day'], '2026-01-03');
        expect((next['accounts'] as List).single, isNot(account));
        await pair.a.close(1000, 'bye');
      },
    );

    test('malformed day secrets are ignored, never partially used', () {
      sampler.setDayKeys({
        '2026-01-02': base64Encode(List.filled(31, 0)),
        'not-a-day': _key(1),
        '2026-01-04': 'not base64!!',
        '2026-01-05': _key(3),
      });
      expect(sampler.hasKeyFor('2026-01-02'), isFalse);
      expect(sampler.hasKeyFor('not-a-day'), isFalse);
      expect(sampler.hasKeyFor('2026-01-04'), isFalse);
      expect(sampler.hasKeyFor('2026-01-05'), isTrue);
    });

    test(
      'midnight closes yesterday under its key and opens the new day once',
      () async {
        final world = await sup.createWorldAsync(
          config: {'capacity': 4},
          worldId: 'did:plc:host/3k2a777777777',
        );
        sampler.attach();
        final pair = MemoryTransportPair();
        await sup.attach(world.key, pair.b, identity: 'did:plc:alice');
        sampler.setDayKeys({'2026-01-02': _key(1), '2026-01-03': _key(2)});
        final first = snapshot();
        expect(first['day'], '2026-01-02');
        final oldAccount = (first['accounts'] as List).single as String;

        // Just after midnight: close the old day with a snapshot taken at the
        // boundary under the old secret, then open the new day. The peer still
        // connected counts for both days, under different keys.
        now = DateTime.utc(2026, 1, 3, 0, 0, 15);
        final samples = sampler.takeSnapshots(now);
        expect(samples, hasLength(2));
        expect(samples[0]['day'], '2026-01-02');
        expect(samples[0]['at'], '2026-01-03T00:00:00.000Z');
        expect(samples[0]['accounts'], [oldAccount]);
        expect(samples[1]['day'], '2026-01-03');
        expect(samples[1]['accounts'], hasLength(1));
        expect(samples[1]['accounts'], isNot([oldAccount]));
        expect(samples[1]['seq'], greaterThan(samples[0]['seq'] as int));
        await pair.a.close(1000, 'bye');
      },
    );

    test(
      'a second sample before the new day key does not close yesterday twice',
      () async {
        final world = await sup.createWorldAsync(
          config: {'capacity': 4},
          worldId: 'did:plc:host/3k2a777777777',
        );
        sampler.attach();
        final pair = MemoryTransportPair();
        await sup.attach(world.key, pair.b, identity: 'did:plc:alice');
        // Only yesterday's key is known.
        sampler.setDayKeys({'2026-01-02': _key(1)});
        expect(snapshot()['day'], '2026-01-02');

        now = DateTime.utc(2026, 1, 3, 0, 0, 15);
        final firstAfterMidnight = sampler.takeSnapshots(now);
        expect(firstAfterMidnight, hasLength(1));
        expect(firstAfterMidnight.single['day'], '2026-01-02');
        // The next tick, still without the new day's secret: nothing.
        now = DateTime.utc(2026, 1, 3, 0, 0, 30);
        expect(sampler.takeSnapshots(now), isEmpty);

        // The key arrives; the new day opens and the closing snapshot is not
        // re-emitted alongside it.
        sampler.setDayKeys({'2026-01-03': _key(2)});
        final opened = sampler.takeSnapshots(now);
        expect(opened, hasLength(1));
        expect(opened.single['day'], '2026-01-03');
        await pair.a.close(1000, 'bye');
      },
    );

    test(
      'a World destroyed before the sample leaves live, its observation still counts',
      () async {
        final world = await sup.createWorldAsync(
          config: {'capacity': 4},
          worldId: 'did:plc:host/3k2a777777777',
        );
        sampler.attach();
        final pair = MemoryTransportPair();
        await sup.attach(world.key, pair.b, identity: 'did:plc:alice');
        sampler.setDayKeys({'2026-01-02': _key(1)});

        // The whole visit — join and World eviction — happens before a sample.
        await sup.destroy(world.key);
        final sample = snapshot();
        expect(sample['connected'], 0);
        expect(sample['capacity'], 0);
        expect(sample['worlds'], isEmpty);
        expect(sample['accounts'], isEmpty);
        // The World and account were observed during the day via the deltas.
        expect(sample['used'], hasLength(1));
        expect(sample['seen'], hasLength(1));
        expect(pair.a.open, isFalse);
      },
    );

    test(
      'a boot ID is 32 lowercase hex and sequence numbers strictly increase',
      () async {
        expect(sampler.boot, matches(r'^[0-9a-f]{32}$'));
        expect(validRuntimeBoot(sampler.boot), isTrue);
        expect(validRuntimeBoot('short'), isFalse);
        sampler.setDayKeys({'2026-01-02': _key(1)});
        expect(snapshot()['seq'], 1);
        expect(snapshot()['seq'], 2);
        expect(snapshot()['seq'], 3);
      },
    );

    test('worlds added after attach get a peer observer', () async {
      sampler.attach();
      sampler.setDayKeys({'2026-01-02': _key(1)});
      final world = await sup.createWorldAsync(
        config: {'capacity': 4},
        worldId: 'did:plc:host/3k2a777777777',
      );
      final pair = MemoryTransportPair();
      await sup.attach(world.key, pair.b, identity: 'did:plc:alice');
      final sample = snapshot();
      expect(sample['connected'], 1);
      expect(sample['seen'], hasLength(1));
      await pair.a.close(1000, 'bye');
    });

    test(
      'old secrets and their pending observations are pruned after rotation',
      () async {
        sampler.setDayKeys({
          '2026-01-01': _key(1),
          '2026-01-02': _key(2),
          '2026-01-03': _key(3),
        });
        // Only the two most recent days survive.
        expect(sampler.hasKeyFor('2026-01-01'), isFalse);
        expect(sampler.hasKeyFor('2026-01-02'), isTrue);
        expect(sampler.hasKeyFor('2026-01-03'), isTrue);
      },
    );
  });
}
