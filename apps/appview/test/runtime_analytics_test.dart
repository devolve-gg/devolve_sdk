// Runtime analytics: the wire contract is the trust boundary, ingest is
// idempotent on (source, boot, seq), live state replaces wholesale and
// goes stale, and the rollup turns observations into honest daily series
// with no invented zeros. Every test is socket-free: in-memory SQLite,
// injected clock, direct calls.
import 'dart:convert';

import 'package:devolve_node/devolve_node.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

const _did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
const _game = 'at://$_did/gg.devolve.game.catalog/3kzaaaaaaaaaa';
const _boot = '0123456789abcdef0123456789abcdef';
const _boot2 = 'fedcba9876543210fedcba9876543210';
const _world = '11111111111111111111111111111111';
const _world2 = '22222222222222222222222222222222';
const _accountA = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _accountB = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const _accountC = 'cccccccccccccccccccccccccccccccc';

Map<String, Object?> _worldJson({
  String id = _world,
  String? game = _game,
  int connected = 0,
  int reserved = 0,
  int capacity = 8,
}) => {
  'id': id,
  'game': ?game,
  'connected': connected,
  'reserved': reserved,
  'capacity': capacity,
};

Map<String, Object?> _sample({
  String boot = _boot,
  int seq = 1,
  String at = '2026-12-03T12:00:00.000Z',
  String day = '2026-12-03',
  int? connected,
  int reserved = 0,
  int? capacity,
  List<String> accounts = const [],
  List<String> seen = const [],
  List<String> used = const [],
  Map<String, Object?>? accountGames,
  List<Map<String, Object?>>? worlds,
  bool? truncated,
}) {
  final ws =
      worlds ??
      [_worldJson(connected: connected ?? 0, capacity: capacity ?? 8)];
  return {
    'boot': boot,
    'seq': seq,
    'at': at,
    'day': day,
    'connected':
        connected ?? ws.fold<int>(0, (n, w) => n + (w['connected'] as int)),
    'reserved': reserved,
    'capacity':
        capacity ?? ws.fold<int>(0, (n, w) => n + (w['capacity'] as int)),
    'accounts': accounts,
    'seen': seen,
    'used': used,
    'accountGames': ?accountGames,
    'worlds': ws,
    'truncated': ?truncated,
  };
}

String _batch(List<Map<String, Object?>> samples, {int v = 1}) =>
    jsonEncode({'v': v, 'samples': samples});

void main() {
  group('decodeRuntimeSample', () {
    test('accepts a well-formed sample and normalises the time to UTC', () {
      final decoded = decodeRuntimeSample(
        _sample(
          at: '2026-12-03T14:00:00+02:00',
          connected: 2,
          reserved: 1,
          accounts: [_accountA, _accountB],
          seen: [_accountC],
          used: [_world2],
          worlds: [_worldJson(connected: 2, reserved: 1, capacity: 8)],
        ),
      );
      expect(decoded, isNotNull);
      expect(decoded!.boot, _boot);
      expect(decoded.seq, 1);
      expect(decoded.at, DateTime.utc(2026, 12, 3, 12));
      expect(decoded.day, '2026-12-03');
      expect(decoded.connected, 2);
      expect(decoded.reserved, 1);
      expect(decoded.accounts, [_accountA, _accountB]);
      expect(decoded.seen, [_accountC]);
      expect(decoded.used, [_world2]);
      expect(decoded.worlds.single.id, _world);
      expect(decoded.worlds.single.game, _game);
      expect(decoded.truncated, isFalse);
    });

    test('decodes per-game account attribution', () {
      final decoded = decodeRuntimeSample(
        _sample(
          connected: 2,
          accounts: [_accountA, _accountB],
          seen: [_accountC],
          accountGames: {
            _game: {
              'connected': [_accountA, _accountB],
              'seen': [_accountC],
            },
          },
        ),
      );
      expect(decoded, isNotNull);
      final inGame = decoded!.accountGames[_game]!;
      expect(inGame.connected, [_accountA, _accountB]);
      expect(inGame.seen, [_accountC]);
    });

    test('rejects accountGames that name keys the flat lists omit', () {
      // A key not in `accounts`.
      expect(
        decodeRuntimeSample(
          _sample(
            accounts: [_accountA],
            accountGames: {
              _game: {
                'connected': [_accountB],
                'seen': const <String>[],
              },
            },
          ),
        ),
        isNull,
      );
      // A seen key not in `seen`.
      expect(
        decodeRuntimeSample(
          _sample(
            seen: [_accountC],
            accountGames: {
              _game: {
                'connected': const <String>[],
                'seen': [_accountA],
              },
            },
          ),
        ),
        isNull,
      );
      // A game that is not a catalog URI.
      expect(
        decodeRuntimeSample(
          _sample(
            accounts: [_accountA],
            accountGames: {
              'https://evil.example': {
                'connected': [_accountA],
                'seen': const <String>[],
              },
            },
          ),
        ),
        isNull,
      );
      // A malformed key.
      expect(
        decodeRuntimeSample(
          _sample(
            accounts: ['short'],
            accountGames: {
              _game: {
                'connected': ['short'],
                'seen': const <String>[],
              },
            },
          ),
        ),
        isNull,
      );
    });

    test('rejects a malformed boot, seq, time, day or count', () {
      expect(decodeRuntimeSample(_sample(boot: 'short')), isNull);
      expect(decodeRuntimeSample(_sample(boot: 'A' * 32)), isNull);
      expect(decodeRuntimeSample({..._sample(), 'seq': -1}), isNull);
      expect(decodeRuntimeSample({..._sample(), 'seq': '1'}), isNull);
      expect(decodeRuntimeSample({..._sample(), 'at': 'noon'}), isNull);
      expect(decodeRuntimeSample({..._sample(), 'day': '2026-12-04'}), isNull);
      expect(decodeRuntimeSample({..._sample(), 'connected': -1}), isNull);
      expect(decodeRuntimeSample({..._sample(), 'capacity': '8'}), isNull);
      expect(decodeRuntimeSample(null), isNull);
      expect(decodeRuntimeSample('sample'), isNull);
    });

    test('a day may name the closing day only at exact UTC midnight', () {
      // A snapshot taken at 00:00:00 still belongs to the day that closed.
      final closing = decodeRuntimeSample(
        _sample(at: '2026-12-04T00:00:00.000Z', day: '2026-12-03'),
      );
      expect(closing, isNotNull);
      expect(closing!.day, '2026-12-03');
      expect(closing.at, DateTime.utc(2026, 12, 4));
      // One millisecond later it is no longer the closing instant.
      expect(
        decodeRuntimeSample(
          _sample(at: '2026-12-04T00:00:00.001Z', day: '2026-12-03'),
        ),
        isNull,
      );
      // The day before yesterday is never accepted.
      expect(
        decodeRuntimeSample(
          _sample(at: '2026-12-04T00:00:00.000Z', day: '2026-12-02'),
        ),
        isNull,
      );
    });

    test('rejects malformed keys, Worlds, game URIs and truncation', () {
      expect(decodeRuntimeSample(_sample(accounts: ['did:plc:alice'])), isNull);
      expect(decodeRuntimeSample(_sample(seen: ['A' * 32])), isNull);
      expect(decodeRuntimeSample(_sample(used: ['short'])), isNull);
      expect(
        decodeRuntimeSample(_sample(worlds: [_worldJson(id: 'not-a-key')])),
        isNull,
      );
      expect(
        decodeRuntimeSample(
          _sample(worlds: [_worldJson(game: 'https://example.com')]),
        ),
        isNull,
      );
      expect(
        decodeRuntimeSample(
          _sample(worlds: [_worldJson(game: 'at://$_did/nope/3kzaaaaaaaaaa')]),
        ),
        isNull,
      );
      expect(decodeRuntimeSample({..._sample(), 'truncated': 'yes'}), isNull);
      // Absent game is allowed: a World without a validated game is still a World.
      expect(
        decodeRuntimeSample(_sample(worlds: [_worldJson(game: null)])),
        isNotNull,
      );
    });

    test('caps key list sizes', () {
      expect(
        decodeRuntimeSample(
          _sample(accounts: List.filled(runtimeMaxAccountKeys + 1, _accountA)),
        ),
        isNull,
      );
      expect(
        decodeRuntimeSample(
          _sample(accounts: List.filled(runtimeMaxAccountKeys, _accountA)),
        ),
        isNotNull,
      );
    });
  });

  group('decodeRuntimeBatch', () {
    test('accepts a batch of well-formed samples', () {
      final batch = decodeRuntimeBatch(
        _batch([
          _sample(seq: 1, at: '2026-12-03T12:00:00.000Z'),
          _sample(seq: 2, at: '2026-12-03T12:00:15.000Z'),
        ]),
      );
      expect(batch, isNotNull);
      expect(batch!.samples.map((s) => s.seq), [1, 2]);
    });

    test(
      'rejects whole-batch faults: version, empty, oversize, junk, one bad sample',
      () {
        expect(decodeRuntimeBatch(_batch([_sample()], v: 2)), isNull);
        expect(decodeRuntimeBatch(jsonEncode({'v': 1, 'samples': []})), isNull);
        expect(decodeRuntimeBatch('not json'), isNull);
        expect(decodeRuntimeBatch('[]'), isNull);
        expect(
          decodeRuntimeBatch(
            _batch(List.generate(runtimeMaxBatch + 1, (i) => _sample(seq: i))),
          ),
          isNull,
        );
        expect(
          decodeRuntimeBatch(
            _batch([_sample(), _sample(seq: 2, day: '2026-12-04')]),
          ),
          isNull,
        );
        // Over the byte limit.
        expect(decodeRuntimeBatch(' ' * (runtimeMaxBodyBytes + 1)), isNull);
      },
    );

    test('sequence numbers within one boot must strictly increase', () {
      expect(
        decodeRuntimeBatch(_batch([_sample(seq: 2), _sample(seq: 2)])),
        isNull,
      );
      expect(
        decodeRuntimeBatch(_batch([_sample(seq: 2), _sample(seq: 1)])),
        isNull,
      );
      // Two boots in one batch are independent.
      expect(
        decodeRuntimeBatch(
          _batch([_sample(boot: _boot, seq: 5), _sample(boot: _boot2, seq: 1)]),
        ),
        isNotNull,
      );
    });

    test('encode round-trips through the decoder', () {
      final original = _sample(
        seq: 3,
        at: '2026-12-03T12:00:30.000Z',
        connected: 1,
        reserved: 2,
        accounts: [_accountA],
        seen: [_accountB],
        used: [_world2],
        worlds: [_worldJson(connected: 1, reserved: 2, capacity: 8)],
      );
      final decoded = decodeRuntimeBatch(_batch([original]))!.samples.single;
      final again = decodeRuntimeBatch(
        encodeRuntimeBatch([decoded]),
      )!.samples.single;
      // Records hold lists, which compare by identity; compare the fields.
      expect(again.boot, decoded.boot);
      expect(again.seq, decoded.seq);
      expect(again.at, decoded.at);
      expect(again.day, decoded.day);
      expect(again.connected, decoded.connected);
      expect(again.reserved, decoded.reserved);
      expect(again.capacity, decoded.capacity);
      expect(again.accounts, decoded.accounts);
      expect(again.seen, decoded.seen);
      expect(again.used, decoded.used);
      expect(again.worlds, decoded.worlds);
      expect(again.truncated, decoded.truncated);
    });
  });

  group('RuntimeSampleIngest', () {
    late AnalyticsStore store;
    late DateTime now;
    late RuntimeSampleIngest ingest;

    setUp(() {
      now = DateTime.utc(2026, 12, 3, 12);
      store = AnalyticsStore.inMemory(now: () => now);
      ingest = RuntimeSampleIngest(store: store, now: () => now);
    });

    tearDown(() => store.close());

    test('a malformed body is refused with an error and nothing stored', () {
      final result = ingest.accept('worker-1', 'not json');
      expect(result.ok, isFalse);
      expect(result.error, isNotNull);
      expect(result.applied, 0);
      expect(store.runtimeLive(now), isNull);
    });

    test(
      'an accepted batch reports applied, duplicates and rejected counts',
      () {
        final body = _batch([
          _sample(seq: 1, connected: 1, worlds: [_worldJson(connected: 1)]),
        ]);
        final first = ingest.accept('worker-1', body);
        expect(first.ok, isTrue);
        expect(first.applied, 1);
        expect(first.duplicates, 0);
        // The same (source, boot, seq) again: a retry, idempotent.
        final retry = ingest.accept('worker-1', body);
        expect(retry.ok, isTrue);
        expect(retry.applied, 0);
        expect(retry.duplicates, 1);
        expect(store.runtimeLive(now)!.slots, 1);
        // A different source with the same body is not a duplicate.
        final other = ingest.accept('worker-2', body);
        expect(other.applied, 1);
        expect(other.duplicates, 0);
      },
    );

    test(
      'dayKeysFor issues today and yesterday, rotates at a new day and prunes older',
      () {
        final keys = ingest.dayKeysFor('2026-12-03');
        expect(keys.containsKey('2026-12-03'), isTrue);
        expect(keys.containsKey('2026-12-02'), isFalse);
        // The same day gives the same secret, not a new one.
        expect(
          ingest.dayKeysFor('2026-12-03')['2026-12-03'],
          keys['2026-12-03'],
        );
        // The next day keeps yesterday's key alongside today's fresh one.
        final nextDay = ingest.dayKeysFor('2026-12-04');
        expect(nextDay.keys, unorderedEquals(['2026-12-03', '2026-12-04']));
        expect(nextDay['2026-12-03'], keys['2026-12-03']);
        expect(nextDay['2026-12-04'], isNot(keys['2026-12-03']));
        // Two days on, the older key is discarded.
        store.pruneRuntimeDayKeys('2026-12-05');
        expect(
          store.runtimeDayKeys('2026-12-05').containsKey('2026-12-03'),
          isFalse,
        );
      },
    );

    test('today is the collector clock\'s UTC day', () {
      expect(ingest.today, '2026-12-03');
      now = DateTime.utc(2026, 12, 4, 0, 0, 1);
      expect(ingest.today, '2026-12-04');
    });
  });

  group('AnalyticsStore runtime batches', () {
    late AnalyticsStore store;
    late DateTime now;

    setUp(() {
      now = DateTime.utc(2026, 12, 3, 12);
      store = AnalyticsStore.inMemory(now: () => now);
    });

    tearDown(() => store.close());

    RuntimeSample s({
      String boot = _boot,
      int seq = 1,
      String day = '2026-12-03',
      DateTime? at,
      int connected = 0,
      int reserved = 0,
      int capacity = 8,
      List<String> accounts = const [],
      List<String> seen = const [],
      List<String> used = const [],
      Map<String, String> usedGames = const {},
      Map<String, RuntimeGameAccounts> accountGames = const {},
      List<RuntimeWorldSample>? worlds,
      bool truncated = false,
    }) => (
      boot: boot,
      seq: seq,
      at: at ?? now,
      day: day,
      connected: connected,
      reserved: reserved,
      capacity: capacity,
      accounts: accounts,
      seen: seen,
      worlds:
          worlds ??
          [
            (
              id: _world,
              game: _game,
              connected: connected,
              reserved: reserved,
              capacity: capacity,
            ),
          ],
      used: used,
      usedGames: usedGames,
      accountGames: accountGames,
      truncated: truncated,
    );

    test('applies a batch and deduplicates on (source, boot, seq)', () {
      final sample = s(seq: 1, connected: 2, accounts: [_accountA, _accountB]);
      expect(store.applyRuntimeBatch('worker-1', [sample], receivedAt: now), (
        applied: 1,
        duplicates: 0,
        rejected: 0,
      ));
      expect(store.applyRuntimeBatch('worker-1', [sample], receivedAt: now), (
        applied: 0,
        duplicates: 1,
        rejected: 0,
      ));
      // Another source is a different key.
      expect(store.applyRuntimeBatch('worker-2', [sample], receivedAt: now), (
        applied: 1,
        duplicates: 0,
        rejected: 0,
      ));
      final live = store.runtimeLive(now)!;
      expect(live.accounts, 2);
      expect(live.slots, 4);
      expect(live.sources, 2);
    });

    test('counts the sequence numbers a source skipped in one boot', () {
      expect(store.runtimeMissedSequences('worker-1'), 0);
      store.applyRuntimeBatch('worker-1', [
        s(seq: 1),
      ], receivedAt: now);
      expect(store.runtimeMissedSequences('worker-1'), 0);
      // A gap of two: seq 2 and 3 never arrived.
      store.applyRuntimeBatch('worker-1', [
        s(seq: 4),
      ], receivedAt: now);
      expect(store.runtimeMissedSequences('worker-1'), 2);
      // Contiguous after the gap: the count stands.
      store.applyRuntimeBatch('worker-1', [
        s(seq: 5),
      ], receivedAt: now);
      expect(store.runtimeMissedSequences('worker-1'), 2);
      // Another source has its own count.
      expect(store.runtimeMissedSequences('worker-2'), 0);
    });

    test('a restart (new boot) is not counted as a gap', () {
      store.applyRuntimeBatch('worker-1', [
        s(seq: 1),
      ], receivedAt: now);
      store.applyRuntimeBatch('worker-1', [
        s(seq: 6),
      ], receivedAt: now);
      expect(store.runtimeMissedSequences('worker-1'), 4);
      // A new boot starting at seq 1 is a restart, not a gap.
      store.applyRuntimeBatch('worker-1', [
        s(seq: 1, boot: _boot2),
      ], receivedAt: now);
      expect(store.runtimeMissedSequences('worker-1'), 0);
    });

    test(
      'live state replaces wholesale, so an empty sample clears it to zero',
      () {
        store.applyRuntimeBatch('worker-1', [
          s(seq: 1, connected: 2, accounts: [_accountA, _accountB]),
        ], receivedAt: now);
        expect(store.runtimeLive(now)!.accounts, 2);
        store.applyRuntimeBatch('worker-1', [
          s(seq: 2, connected: 0, accounts: const []),
        ], receivedAt: now);
        final live = store.runtimeLive(now)!;
        expect(live.accounts, 0);
        expect(live.occupiedWorlds, 0);
        expect(live.slots, 0);
        // A fresh source with an empty sample is a real zero, not unknown.
        expect(live.sources, 1);
      },
    );

    test('occupied Worlds counts only Worlds with a connected peer', () {
      store.applyRuntimeBatch('worker-1', [
        s(
          seq: 1,
          connected: 1,
          reserved: 3,
          capacity: 12,
          worlds: [
            (id: _world, game: _game, connected: 1, reserved: 1, capacity: 4),
            (id: _world2, game: _game, connected: 0, reserved: 2, capacity: 8),
          ],
        ),
      ], receivedAt: now);
      final live = store.runtimeLive(now)!;
      expect(live.occupiedWorlds, 1);
      expect(live.slots, 1);
    });

    test(
      'an older sample from the same boot is rejected after a newer one',
      () {
        store.applyRuntimeBatch('worker-1', [
          s(seq: 5, connected: 3),
        ], receivedAt: now);
        expect(
          store.applyRuntimeBatch('worker-1', [
            s(seq: 4, connected: 1),
          ], receivedAt: now),
          (applied: 0, duplicates: 0, rejected: 1),
        );
        expect(store.runtimeLive(now)!.slots, 3);
      },
    );

    test('a new boot supersedes the old one, but not a newer live report', () {
      store.applyRuntimeBatch('worker-1', [
        s(seq: 9, connected: 2),
      ], receivedAt: now);
      // A restarted runtime: new boot, sequence resets.
      expect(
        store.applyRuntimeBatch('worker-1', [
          s(boot: _boot2, seq: 1, connected: 1),
        ], receivedAt: now),
        (applied: 1, duplicates: 0, rejected: 0),
      );
      expect(store.runtimeLive(now)!.slots, 1);
      expect(store.runtimeLive(now)!.accounts, 0);
    });

    test('top-level counters must agree with the Worlds unless truncated', () {
      final inconsistent = (
        boot: _boot,
        seq: 1,
        at: now,
        day: '2026-12-03',
        connected: 7,
        reserved: 0,
        capacity: 8,
        accounts: const <String>[],
        seen: const <String>[],
        worlds: const [
          (id: _world, game: _game, connected: 1, reserved: 0, capacity: 8),
        ],
        used: const <String>[],
        usedGames: const <String, String>{},
        accountGames: const <String, RuntimeGameAccounts>{},
        truncated: false,
      );
      expect(
        store.applyRuntimeBatch('worker-1', [inconsistent], receivedAt: now),
        (applied: 0, duplicates: 0, rejected: 1),
      );
      // Flagged truncated: the counters are allowed to exceed the listed Worlds.
      final truncated = (
        boot: _boot,
        seq: 1,
        at: now,
        day: '2026-12-03',
        connected: 7,
        reserved: 0,
        capacity: 8,
        accounts: const <String>[],
        seen: const <String>[],
        worlds: const [
          (id: _world, game: _game, connected: 1, reserved: 0, capacity: 8),
        ],
        used: const <String>[],
        usedGames: const <String, String>{},
        accountGames: const <String, RuntimeGameAccounts>{},
        truncated: true,
      );
      expect(
        store.applyRuntimeBatch('worker-1', [truncated], receivedAt: now),
        (applied: 1, duplicates: 0, rejected: 0),
      );
    });

    test('live totals drop a source after 45 seconds without a report', () {
      store.applyRuntimeBatch('worker-1', [
        s(seq: 1, connected: 2),
      ], receivedAt: now);
      expect(store.runtimeLive(now.add(const Duration(seconds: 44)))!.slots, 2);
      expect(store.runtimeLive(now.add(const Duration(seconds: 46))), isNull);
    });

    test('one account connected on two sources counts once', () {
      store.applyRuntimeBatch('worker-1', [
        s(seq: 1, connected: 1, accounts: [_accountA]),
      ], receivedAt: now);
      store.applyRuntimeBatch('worker-2', [
        s(seq: 1, connected: 1, accounts: [_accountA]),
      ], receivedAt: now);
      final live = store.runtimeLive(now)!;
      expect(live.accounts, 1);
      expect(live.slots, 2);
    });

    test('day sets take connected keys and the seen/used deltas', () {
      store.applyRuntimeBatch('worker-1', [
        s(
          seq: 1,
          connected: 1,
          accounts: [_accountA],
          seen: [_accountB],
          used: [_world2],
          worlds: [
            (id: _world, game: _game, connected: 1, reserved: 0, capacity: 8),
          ],
        ),
      ], receivedAt: now);
      expect(store.runtimeSeenCount('2026-12-03', 'account'), 2);
      expect(store.runtimeSeenCount('2026-12-03', 'world'), 2);
      // The same keys on a later sample do not add to the day count.
      store.applyRuntimeBatch('worker-1', [
        s(
          seq: 2,
          connected: 1,
          accounts: [_accountA, _accountB],
          used: [_world],
          worlds: [
            (id: _world, game: _game, connected: 1, reserved: 0, capacity: 8),
          ],
        ),
      ], receivedAt: now);
      expect(store.runtimeSeenCount('2026-12-03', 'account'), 2);
      expect(store.runtimeSeenCount('2026-12-03', 'world'), 2);
    });

    test(
      'peak slots is the highest installation-wide total at one boundary, never a sum of per-source peaks',
      () {
        final t1 = DateTime.utc(2026, 12, 3, 12, 0, 0);
        final t2 = DateTime.utc(2026, 12, 3, 12, 0, 15);
        // Source A peaks at 5 at t1; source B peaks at 4 at t2. A sum of
        // per-source peaks would be 9, but the installation never had 9 at once.
        store.applyRuntimeBatch('worker-a', [
          s(boot: _boot, seq: 1, at: t1, connected: 5),
        ], receivedAt: t1);
        store.applyRuntimeBatch('worker-b', [
          s(boot: _boot2, seq: 1, at: t1, connected: 1),
        ], receivedAt: t1);
        store.applyRuntimeBatch('worker-b', [
          s(boot: _boot2, seq: 2, at: t2, connected: 4),
        ], receivedAt: t2);
        store.applyRuntimeBatch('worker-a', [
          s(boot: _boot, seq: 2, at: t2, connected: 2),
        ], receivedAt: t2);
        // t1: 5 + 1 = 6. t2: 2 + 4 = 6.
        expect(store.peakRuntimeSlots('2026-12-03'), 6);
      },
    );
  });

  group('RuntimeRollup', () {
    late AnalyticsStore store;
    late RuntimeRollup rollup;
    late DateTime now;

    setUp(() {
      now = DateTime.utc(2026, 12, 3, 12);
      store = AnalyticsStore.inMemory(now: () => now);
      rollup = RuntimeRollup(store: store, now: () => now);
    });

    tearDown(() => store.close());

    RuntimeSample s({
      String boot = _boot,
      int seq = 1,
      String day = '2026-12-03',
      DateTime? at,
      int connected = 0,
      List<String> accounts = const [],
      List<String> seen = const [],
      List<String> used = const [],
      Map<String, String> usedGames = const {},
      Map<String, RuntimeGameAccounts> accountGames = const {},
      List<RuntimeWorldSample>? worlds,
    }) {
      final ws =
          worlds ??
          [
            (
              id: _world,
              game: _game,
              connected: connected,
              reserved: 0,
              capacity: 8,
            ),
          ];
      return (
        boot: boot,
        seq: seq,
        at: at ?? now,
        day: day,
        connected: connected,
        reserved: 0,
        // A sample's counters must agree with its Worlds unless truncated,
        // so two Worlds report the sum of their capacities.
        capacity: ws.fold<int>(0, (n, w) => n + w.capacity),
        accounts: accounts,
        seen: seen,
        worlds: ws,
        used: used,
        usedGames: usedGames,
        accountGames: accountGames,
        truncated: false,
      );
    }

    void report(String source, RuntimeSample sample, {DateTime? receivedAt}) =>
        store.applyRuntimeBatch(source, [
          sample,
        ], receivedAt: receivedAt ?? now);

    test(
      'writes today partial, finalizes closed days complete, and never invents zeros',
      () {
        report('worker-1', s(seq: 1, connected: 1, accounts: [_accountA]));
        rollup.tick('2026-12-03');
        expect(rollup.lastTick!.live, isTrue);
        expect(rollup.lastTick!.finalized, isEmpty);
        expect(
          store.runtimeDaily('2026-12-03', AnalyticsMetric.activeAccounts),
          (value: 1, coverage: AnalyticsCoverage.partial),
        );
        expect(store.runtimeDaily('2026-12-03', AnalyticsMetric.worldsUsed), (
          value: 1,
          coverage: AnalyticsCoverage.partial,
        ));
        expect(store.runtimeDaily('2026-12-03', AnalyticsMetric.peakSlots), (
          value: 1,
          coverage: AnalyticsCoverage.partial,
        ));
        // No data for the prior day: no row, and the series says unavailable.
        expect(
          store.runtimeDaily('2026-12-02', AnalyticsMetric.activeAccounts),
          isNull,
        );

        final nextDay = DateTime.utc(2026, 12, 4, 0, 5);
        now = nextDay;
        rollup.tick('2026-12-04');
        expect(rollup.lastTick!.finalized, ['2026-12-03']);
        expect(rollup.lastTick!.live, isFalse);
        expect(
          store.runtimeDaily('2026-12-03', AnalyticsMetric.activeAccounts),
          (value: 1, coverage: AnalyticsCoverage.complete),
        );
      },
    );

    test('the first tick seeds from the day before the earliest sample', () {
      // A sample arrives yesterday, before the first tick runs today.
      final yesterday = DateTime.utc(2026, 12, 2, 23, 59, 45);
      report(
        'worker-1',
        s(
          seq: 1,
          at: yesterday,
          day: '2026-12-02',
          connected: 1,
          accounts: [_accountA],
        ),
        receivedAt: yesterday,
      );
      now = DateTime.utc(2026, 12, 3, 0, 5);
      rollup.tick('2026-12-03');
      // 2026-12-02 is finalized, not skipped.
      expect(rollup.lastTick!.finalized, ['2026-12-02']);
      expect(
        store
            .runtimeDaily('2026-12-02', AnalyticsMetric.activeAccounts)!
            .coverage,
        AnalyticsCoverage.complete,
      );
    });

    test('a closed day with no sample finalizes to nothing', () {
      report('worker-1', s(seq: 1, connected: 1, accounts: [_accountA]));
      rollup.tick('2026-12-03');
      now = DateTime.utc(2026, 12, 6, 0, 5);
      rollup.tick('2026-12-06');
      expect(rollup.lastTick!.finalized, ['2026-12-03']);
      expect(
        store.runtimeDaily('2026-12-04', AnalyticsMetric.activeAccounts),
        isNull,
      );
      expect(
        store.runtimeDaily('2026-12-05', AnalyticsMetric.activeAccounts),
        isNull,
      );
    });

    test('a fresh source with an empty sample writes a real zero', () {
      report('worker-1', s(seq: 1, connected: 0));
      rollup.tick('2026-12-03');
      expect(store.runtimeDaily('2026-12-03', AnalyticsMetric.peakSlots), (
        value: 0,
        coverage: AnalyticsCoverage.partial,
      ));
      expect(store.runtimeDaily('2026-12-03', AnalyticsMetric.activeAccounts), (
        value: 0,
        coverage: AnalyticsCoverage.partial,
      ));
    });

    test('stale sources are pruned and leave live totals', () {
      report('worker-1', s(seq: 1, connected: 2, accounts: [_accountA]));
      rollup.tick('2026-12-03');
      expect(rollup.lastTick!.live, isTrue);
      now = now.add(const Duration(seconds: 46));
      rollup.tick('2026-12-03');
      expect(rollup.lastTick!.live, isFalse);
      expect(store.runtimeLive(now), isNull);
    });

    test(
      'a series reports live metrics only for days that actually recorded a level',
      () {
        // One level on 2026-12-03; nothing on 2026-12-04 or 2026-12-05.
        report('worker-1', s(seq: 1, connected: 1, accounts: [_accountA]));
        rollup.tick('2026-12-03');
        now = DateTime.utc(2026, 12, 3, 12);
        final series = rollup.series(
          AnalyticsMetric.connectedAccounts,
          '2026-12-02',
          '2026-12-05',
        );
        expect(series.source, 'runtime');
        expect(series.metric, AnalyticsMetric.connectedAccounts);
        // The account count is 1 (the connected account key), not the slot count.
        expect(series.points.map((p) => p.value), [null, 1, null]);
        expect(series.points.map((p) => p.coverage), [
          AnalyticsCoverage.unavailable,
          AnalyticsCoverage.partial,
          AnalyticsCoverage.unavailable,
        ]);
      },
    );

    test(
      'a closed day reports the level it closed at, complete; today stays partial',
      () {
        // Two ticks on the same day: the later level replaces the earlier.
        report('worker-1', s(seq: 1, connected: 1, accounts: [_accountA]));
        rollup.tick('2026-12-03');
        now = DateTime.utc(2026, 12, 3, 12, 10);
        report(
          'worker-1',
          s(seq: 2, connected: 3, accounts: [_accountA]),
          receivedAt: now,
        );
        rollup.tick('2026-12-03');
        // A level recorded after the day closed belongs to the next day.
        now = DateTime.utc(2026, 12, 4, 0, 10);
        report(
          'worker-1',
          s(seq: 3, connected: 5, accounts: [_accountA]),
          receivedAt: now,
        );
        rollup.tick('2026-12-04');
        final series = rollup.series(
          AnalyticsMetric.connectedSlots,
          '2026-12-03',
          '2026-12-05',
        );
        expect(series.points.map((p) => p.value), [3, 5]);
        expect(series.points.map((p) => p.coverage), [
          AnalyticsCoverage.complete,
          AnalyticsCoverage.partial,
        ]);
        expect(
          rollup
              .series(
                AnalyticsMetric.occupiedWorlds,
                '2026-12-03',
                '2026-12-04',
              )
              .points
              .single
              .value,
          1,
        );
      },
    );

    test(
      'with expected sources, a closed day missing one is partial, not complete',
      () {
        // Two runtimes are expected. On 2026-12-03 only worker-1 reported,
        // so a day that looks normal is really missing half the coverage.
        final withExpected = RuntimeRollup(
          store: store,
          now: () => now,
          expectedSources: {'worker-1', 'worker-2'},
        );
        report('worker-1', s(seq: 1, connected: 1, accounts: [_accountA]));
        withExpected.tick('2026-12-03');
        now = DateTime.utc(2026, 12, 4, 0, 5);
        withExpected.tick('2026-12-04');
        expect(withExpected.lastTick!.finalized, ['2026-12-03']);
        expect(
          store.runtimeDaily('2026-12-03', AnalyticsMetric.activeAccounts),
          (value: 1, coverage: AnalyticsCoverage.partial),
        );
        final closed = withExpected.series(
          AnalyticsMetric.activeAccounts,
          '2026-12-03',
          '2026-12-04',
        );
        expect(closed.points.single.value, 1);
        expect(closed.points.single.coverage, AnalyticsCoverage.partial);

        // A day both runtimes reported is complete.
        now = DateTime.utc(2026, 12, 4, 12);
        report(
          'worker-1',
          s(
            seq: 2,
            day: '2026-12-04',
            at: now,
            connected: 1,
            accounts: [_accountA],
          ),
          receivedAt: now,
        );
        report(
          'worker-2',
          s(seq: 1, day: '2026-12-04', connected: 2, accounts: [_accountB], worlds: [
            (
              id: _world2,
              game: _game,
              connected: 2,
              reserved: 0,
              capacity: 8,
            ),
          ]),
          receivedAt: now,
        );
        withExpected.tick('2026-12-04');
        now = DateTime.utc(2026, 12, 5, 0, 5);
        withExpected.tick('2026-12-05');
        expect(
          store.runtimeDaily('2026-12-04', AnalyticsMetric.activeAccounts),
          (value: 2, coverage: AnalyticsCoverage.complete),
        );
      },
    );

    test(
      'the finalized coverage is what an old closed day reads back, after '
      'boundary rows have been pruned',
      () {
        final withExpected = RuntimeRollup(
          store: store,
          now: () => now,
          expectedSources: {'worker-1', 'worker-2'},
        );
        report('worker-1', s(seq: 1, connected: 1, accounts: [_accountA]));
        withExpected.tick('2026-12-03');
        now = DateTime.utc(2026, 12, 4, 0, 5);
        withExpected.tick('2026-12-04');
        // Past the 48-hour boundary retention: the rows the finalize pass
        // used are gone, but the verdict must not change.
        now = DateTime.utc(2026, 12, 10, 0, 5);
        withExpected.tick('2026-12-10');
        expect(store.runtimeSourcesOnDay('2026-12-03'), isEmpty);
        final closed = withExpected.series(
          AnalyticsMetric.activeAccounts,
          '2026-12-03',
          '2026-12-04',
        );
        expect(closed.points.single.value, 1);
        expect(closed.points.single.coverage, AnalyticsCoverage.partial);
      },
    );

    test('without expected sources a closed day is complete as before', () {
      report('worker-1', s(seq: 1, connected: 1, accounts: [_accountA]));
      rollup.tick('2026-12-03');
      now = DateTime.utc(2026, 12, 4, 0, 5);
      rollup.tick('2026-12-04');
      expect(
        store.runtimeDaily('2026-12-03', AnalyticsMetric.activeAccounts),
        (value: 1, coverage: AnalyticsCoverage.complete),
      );
    });

    test(
      'day metrics come from finalized rows and unavailable when absent',
      () {
        report(
          'worker-1',
          s(seq: 1, connected: 1, accounts: [_accountA], seen: [_accountB]),
        );
        rollup.tick('2026-12-03');
        final series = rollup.series(
          AnalyticsMetric.activeAccounts,
          '2026-12-02',
          '2026-12-05',
        );
        expect(series.points.map((p) => p.value), [null, 2, null]);
        expect(series.points.map((p) => p.coverage), [
          AnalyticsCoverage.unavailable,
          AnalyticsCoverage.partial,
          AnalyticsCoverage.unavailable,
        ]);
        now = DateTime.utc(2026, 12, 4, 0, 5);
        rollup.tick('2026-12-04');
        final closed = rollup.series(
          AnalyticsMetric.activeAccounts,
          '2026-12-03',
          '2026-12-04',
        );
        expect(closed.points.single.value, 2);
        expect(closed.points.single.coverage, AnalyticsCoverage.complete);
      },
    );

    test(
      'CatalogRollup.tick drives the runtime rollup on the same boundary',
      () async {
        final db = sqlite3.openInMemory();
        final directory = GameDirectory(
          db,
          source: 'http://pds.test',
          now: () => now,
        );
        final catalog = CatalogRollup(
          directory: directory,
          store: store,
          now: () => now,
        );
        addTearDown(db.dispose);

        report('worker-1', s(seq: 1, connected: 1, accounts: [_accountA]));
        await catalog.tick();
        expect(catalog.runtime.lastTick, isNotNull);
        expect(catalog.runtime.lastTick!.live, isTrue);
        expect(
          store
              .runtimeDaily('2026-12-03', AnalyticsMetric.activeAccounts)!
              .value,
          1,
        );

        // The next day finalizes the closed day through the same tick.
        now = DateTime.utc(2026, 12, 4, 0, 5);
        await catalog.tick();
        expect(catalog.runtime.lastTick!.finalized, ['2026-12-03']);
      },
    );

    test('attributes world-level metrics per game from each sample', () {
      const other = 'at://did:plc:bbbb/gg.devolve.game.catalog/3kzbbbbbbbbbb';
      report(
        'worker-1',
        s(
          seq: 1,
          connected: 3,
          accounts: [_accountA, _accountB],
          worlds: [
            (id: _world, game: _game, connected: 2, reserved: 0, capacity: 8),
            (id: _world2, game: other, connected: 1, reserved: 0, capacity: 8),
          ],
        ),
      );
      rollup.tick('2026-12-03');
      // Each game sees only its own Worlds and slots.
      expect(store.runtimeGameWorldsUsed('2026-12-03', _game), 1);
      expect(store.runtimeGameWorldsUsed('2026-12-03', other), 1);
      expect(store.peakRuntimeGameSlots('2026-12-03', _game), 2);
      expect(store.peakRuntimeGameSlots('2026-12-03', other), 1);
      expect(
        rollup.gameSeries(
          AnalyticsMetric.worldsUsed,
          _game,
          '2026-12-03',
          '2026-12-04',
        ).points.single.value,
        1,
      );
      // The installation-wide figure still counts both.
      expect(
        store.runtimeDaily('2026-12-03', AnalyticsMetric.worldsUsed)!.value,
        2,
      );
    });

    test('attributes connected accounts per game from accountGames', () {
      const other = 'at://did:plc:bbbb/gg.devolve.game.catalog/3kzbbbbbbbbbb';
      report(
        'worker-1',
        s(
          seq: 1,
          connected: 3,
          accounts: [_accountA, _accountB, _accountC],
          accountGames: {
            _game: (connected: [_accountA, _accountB], seen: const []),
            other: (connected: [_accountC], seen: const []),
          },
          worlds: [
            (id: _world, game: _game, connected: 2, reserved: 0, capacity: 8),
            (id: _world2, game: other, connected: 1, reserved: 0, capacity: 8),
          ],
        ),
      );
      rollup.tick('2026-12-03');
      // Each game sees only the accounts attributed to it.
      expect(store.runtimeGameAccountsSeen('2026-12-03', _game), 2);
      expect(store.runtimeGameAccountsSeen('2026-12-03', other), 1);
      expect(
        rollup.gameSeries(
          AnalyticsMetric.activeAccounts,
          _game,
          '2026-12-03',
          '2026-12-04',
        ).points.single.value,
        2,
      );
      // Installation-wide is still three.
      expect(
        store.runtimeDaily('2026-12-03', AnalyticsMetric.activeAccounts)!.value,
        3,
      );
      // The live per-game level records the distinct accounts in that game.
      expect(store.runtimeGameLevelAtEndOf('2026-12-03', _game)!.accounts, 2);
      expect(store.runtimeGameLevelAtEndOf('2026-12-03', other)!.accounts, 1);
    });

    test('an account connected in two games counts once in each', () {
      const other = 'at://did:plc:bbbb/gg.devolve.game.catalog/3kzbbbbbbbbbb';
      report(
        'worker-1',
        s(
          seq: 1,
          connected: 2,
          accounts: [_accountA],
          accountGames: {
            _game: (connected: [_accountA], seen: const []),
            other: (connected: [_accountA], seen: const []),
          },
          worlds: [
            (id: _world, game: _game, connected: 1, reserved: 0, capacity: 8),
            (id: _world2, game: other, connected: 1, reserved: 0, capacity: 8),
          ],
        ),
      );
      rollup.tick('2026-12-03');
      expect(store.runtimeGameAccountsSeen('2026-12-03', _game), 1);
      expect(store.runtimeGameAccountsSeen('2026-12-03', other), 1);
      expect(
        store.runtimeDaily('2026-12-03', AnalyticsMetric.activeAccounts)!.value,
        1,
      );
    });

    test('the audience for a runtime day is its distinct accounts', () {
      // Three distinct accounts: under the minimum of five, so withheld.
      report(
        'worker-1',
        s(
          seq: 1,
          connected: 3,
          accounts: [_accountA, _accountB, _accountC],
          accountGames: {
            _game: (
              connected: [_accountA, _accountB, _accountC],
              seen: const [],
            ),
          },
          worlds: [
            (id: _world, game: _game, connected: 3, reserved: 0, capacity: 8),
          ],
        ),
      );
      rollup.tick('2026-12-03');
      expect(rollup.gameAudience('2026-12-03', _game), 3);
    });

    test('a used World with a game counts for that game via the delta', () {
      // A World used between samples, attributed by usedGames rather than a
      // live Worlds entry.
      report(
        'worker-1',
        s(
          seq: 1,
          connected: 0,
          used: [_world2],
          usedGames: {_world2: _game},
          worlds: const [],
        ),
      );
      rollup.tick('2026-12-03');
      expect(store.runtimeGameWorldsUsed('2026-12-03', _game), 1);
      expect(store.runtimeGameWorldsUsed('2026-12-03', _world), 0);
    });

    test('a World with no game counts installation-wide and for no game', () {
      report(
        'worker-1',
        s(
          seq: 1,
          connected: 1,
          accounts: [_accountA],
          worlds: [
            (id: _world, game: null, connected: 1, reserved: 0, capacity: 8),
          ],
        ),
      );
      rollup.tick('2026-12-03');
      expect(
        store.runtimeDaily('2026-12-03', AnalyticsMetric.worldsUsed)!.value,
        1,
      );
      expect(store.runtimeGameWorldsUsed('2026-12-03', _game), 0);
      expect(store.peakRuntimeGameSlots('2026-12-03', _game), isNull);
    });

    test('a game with no sample on a day has no per-game row', () {
      rollup.tick('2026-12-03');
      expect(
        rollup
            .gameSeries(
              AnalyticsMetric.worldsUsed,
              _game,
              '2026-12-03',
              '2026-12-04',
            )
            .points
            .single
            .coverage,
        AnalyticsCoverage.unavailable,
      );
      expect(store.runtimeGameDaily('2026-12-03', _game, AnalyticsMetric.worldsUsed), isNull);
    });

    test('per-game live level is the last recorded during the day', () {
      report(
        'worker-1',
        s(
          seq: 1,
          connected: 2,
          worlds: [
            (id: _world, game: _game, connected: 2, reserved: 0, capacity: 8),
          ],
        ),
      );
      rollup.tick('2026-12-03');
      expect(
        rollup
            .gameSeries(
              AnalyticsMetric.occupiedWorlds,
              _game,
              '2026-12-03',
              '2026-12-04',
            )
            .points
            .single
            .value,
        1,
      );
      expect(
        rollup
            .gameSeries(
              AnalyticsMetric.connectedSlots,
              _game,
              '2026-12-03',
              '2026-12-04',
            )
            .points
            .single
            .value,
        2,
      );
      // A day with no per-game level is unavailable, never a carry-over.
      expect(
        store.runtimeGameLevelAtEndOf('2026-12-04', _game),
        isNull,
      );
    });
  });

  group('runtime analytics query', () {
    const base = {'from': '2026-12-01', 'to': '2026-12-04'};

    test('runtime metrics are installation-wide and refuse a game scope', () {
      for (final m in AnalyticsMetric.values.where((m) => m.isRuntime)) {
        final ok = parseAnalyticsQuery({...base, 'metric': m.wireValue});
        expect(ok.error, isNull, reason: m.wireValue);
        expect(ok.game, isNull);
        expect(
          parseAnalyticsQuery({
            ...base,
            'metric': m.wireValue,
            'game': _game,
          }).error,
          contains('not a valid scope'),
          reason: m.wireValue,
        );
      }
      // Runtime and per-game sets do not overlap.
      for (final m in AnalyticsMetric.values.where((m) => m.isRuntime)) {
        expect(m.isPerGame, isFalse, reason: m.wireValue);
      }
    });

    test('the runtime metric set matches the documented wire values', () {
      expect(
        AnalyticsMetric.values
            .where((m) => m.isRuntime)
            .map((m) => m.wireValue),
        [
          'connected_accounts',
          'active_accounts',
          'occupied_worlds',
          'worlds_used',
          'connected_slots',
          'peak_slots',
        ],
      );
      expect(
        AnalyticsMetric.values.where((m) => m.isLive).map((m) => m.wireValue),
        ['connected_accounts', 'occupied_worlds', 'connected_slots'],
      );
      for (final m in AnalyticsMetric.values.where((m) => m.isRuntime)) {
        expect(m.unit, 'count');
      }
    });
  });
}
