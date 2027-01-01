// Catalog analytics: the outbox records every catalog transition next to
// the directory write, the snapshot counts with the directory's own rules,
// and the rollup turns transitions into honest day-by-day series — with no
// invented history and no double counting.
import 'package:devolve_node/devolve_node.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:multiformats/multiformats.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

typedef Json = Map<String, dynamic>;

const _didA = 'did:plc:aaaa';
const _didB = 'did:plc:bbbb';
const _game1 = '3kzaaaaaaaaaa';
const _game2 = '3kzbbbbbbbbbb';
const _game3 = '3kzcccccccccc';

String _uri(String did, String rkey) => 'at://$did/$catalogCollection/$rkey';

/// A build reference that passes `GameListing.fromRecord` validation.
/// [n] selects a valid base-32 CID body and a valid TID record key.
Json _build(int n) => {
  'uri':
      'at://$_didA/gg.devolve.game.build/${List.filled(31, 'a').join()}${const ['a', 'b', 'c', 'd'][n % 4]}',
  'cid': 'bafyrei${List.filled(52, 'a').join()}'.replaceRange(
    7,
    8,
    const ['a', 'b', 'c', 'd'][n % 4],
  ),
};

String _cid(Json value) =>
    CID.createFromBytes(dagCborEncode(value), Multicodec.dagCbor).toString();

Json _listing(String name, {Json? build}) => {
  r'$type': catalogCollection,
  'name': name,
  'tagline': '$name, in two minutes.',
  'playUrl': 'https://play.example/${name.toLowerCase()}',
  'updatedAt': '2026-12-03T09:00:00.000Z',
  'build': ?build,
};

void main() {
  late Database db;
  late GameDirectory directory;
  late AnalyticsStore store;
  late CatalogRollup rollup;
  late DateTime now;
  final blockedDids = <String>{};
  final blockedGames = <String>{};

  setUp(() {
    now = DateTime.utc(2026, 12, 3, 12);
    blockedDids.clear();
    blockedGames.clear();
    db = sqlite3.openInMemory();
    directory = GameDirectory(
      db,
      source: 'http://pds.test',
      now: () => now,
      blockedDids: blockedDids,
      blockedGames: blockedGames,
    );
    store = AnalyticsStore.inMemory(now: () => now);
    rollup = CatalogRollup(directory: directory, store: store, now: () => now);
  });

  tearDown(() {
    store.close();
    db.dispose();
  });

  Future<void> apply(
    int seq,
    String repo,
    String rkey, {
    String action = 'create',
    Json? record,
  }) => directory.onCommit(
    FirehoseCommit(
      seq: seq,
      repo: repo,
      time: now,
      ops: [
        FirehoseOp(
          action: action,
          path: '$catalogCollection/$rkey',
          cid: record == null ? null : _cid(record),
          record: record,
        ),
      ],
    ),
  );

  Future<void> tick() => rollup.tick();

  List<CatalogTransition> transitions() =>
      directory.outbox.readAfter(null, limit: 100);

  group('CatalogOutbox', () {
    test('first listing is a publish; the same CID twice is one row', () async {
      await apply(1, _didA, _game1, record: _listing('Alpha'));
      await apply(2, _didA, _game1, record: _listing('Alpha'));
      expect(transitions().map((t) => t.kind), ['publish']);
    });

    test('rename is update_other and never a release', () async {
      await apply(
        1,
        _didA,
        _game1,
        record: _listing('Alpha', build: _build(1)),
      );
      await apply(
        2,
        _didA,
        _game1,
        record: _listing('Alpha Two', build: _build(1)),
      );
      final rows = transitions();
      expect(rows.map((t) => t.kind), ['publish', 'update_other']);
      expect(rows[1].newBuild, contains('"cid"'));
    });

    test('a changed build reference is update_build', () async {
      await apply(
        1,
        _didA,
        _game1,
        record: _listing('Alpha', build: _build(1)),
      );
      await apply(
        2,
        _didA,
        _game1,
        record: _listing('Alpha', build: _build(2)),
      );
      expect(transitions().map((t) => t.kind), ['publish', 'update_build']);
    });

    test('rollback to a previous build is also update_build', () async {
      await apply(
        1,
        _didA,
        _game1,
        record: _listing('Alpha', build: _build(1)),
      );
      await apply(
        2,
        _didA,
        _game1,
        record: _listing('Alpha', build: _build(2)),
      );
      await apply(
        3,
        _didA,
        _game1,
        record: _listing('Alpha', build: _build(1)),
      );
      expect(transitions().map((t) => t.kind), [
        'publish',
        'update_build',
        'update_build',
      ]);
    });

    test('delete is unpublish; a revival is publish again', () async {
      await apply(1, _didA, _game1, record: _listing('Alpha'));
      await apply(2, _didA, _game1, action: 'delete');
      await apply(3, _didA, _game1, record: _listing('Alpha'));
      expect(transitions().map((t) => t.kind), [
        'publish',
        'unpublish',
        'publish',
      ]);
    });

    test(
      'a blocked game records a block transition before its rows go',
      () async {
        await apply(1, _didA, _game1, record: _listing('Alpha'));
        await apply(2, _didA, _game2, record: _listing('Beta'));
        directory.purgeBlockedGame(_uri(_didA, _game1));
        final blocks = transitions().where((t) => t.kind == 'block').toList();
        expect(blocks, hasLength(1));
        expect(blocks.single.uri, _uri(_didA, _game1));
        expect(directory.counts().listed, 1);
      },
    );

    test('a blocked DID records one block per game', () async {
      await apply(1, _didA, _game1, record: _listing('Alpha'));
      await apply(2, _didA, _game2, record: _listing('Beta'));
      directory.purgeBlockedDid(_didA);
      expect(
        transitions().where((t) => t.kind == 'block').map((t) => t.uri),
        unorderedEquals([_uri(_didA, _game1), _uri(_didA, _game2)]),
      );
    });

    test('a blocked DID skips games that were already deleted', () async {
      await apply(1, _didA, _game1, record: _listing('Alpha'));
      await apply(2, _didA, _game2, record: _listing('Beta'));
      await apply(3, _didA, _game3, record: _listing('Gamma'));
      await apply(4, _didA, _game2, action: 'delete');
      directory.purgeBlockedDid(_didA);
      expect(
        transitions().where((t) => t.kind == 'block').map((t) => t.uri),
        unorderedEquals([_uri(_didA, _game1), _uri(_didA, _game3)]),
      );
    });

    test('blocking an already deleted game records nothing', () async {
      await apply(1, _didA, _game1, record: _listing('Alpha'));
      await apply(2, _didA, _game1, action: 'delete');
      directory.purgeBlockedGame(_uri(_didA, _game1));
      expect(
        transitions().where((t) => t.kind == 'block'),
        isEmpty,
      );
    });
  });

  group('CatalogSnapshot', () {
    test(
      'counts eligible games, publishers, and Worlds with directory rules',
      () async {
        await apply(1, _didA, _game1, record: _listing('Alpha'));
        await apply(2, _didA, _game2, record: _listing('Beta'));
        await apply(3, _didB, _game3, record: _listing('Gamma'));
        db.execute(
          'INSERT INTO hub_sessions (did, rkey, uri, cid, game_uri, endpoint, template, capacity, '
          'listed, hosting, status, label, created_at, expires_at, indexed_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
          [
            _didA,
            '3kzwaaaaaaaaa',
            'at://$_didA/$sessionCollection/3kzwaaaaaaaaa',
            'bafy',
            _uri(_didA, _game1),
            null,
            null,
            8,
            1,
            null,
            'active',
            null,
            now.toIso8601String(),
            now.add(const Duration(hours: 1)).toIso8601String(),
            now.toIso8601String(),
          ],
        );
        final snap = directory.catalogSnapshot();
        expect(snap.published, 3);
        expect(snap.listed, 3);
        expect(snap.publishers, 2);
        expect(snap.activePublicWorlds, 1);
        expect(snap.worldCapacity, 8);
      },
    );

    test('a soft-hidden game is published but not listed', () async {
      await apply(1, _didA, _game1, record: _listing('Alpha'));
      await apply(2, _didA, _game2, record: _listing('Beta'));
      db.execute(
        'INSERT INTO feed_curation (game_uri, hidden, note, updated_at) VALUES (?, 1, ?, ?)',
        [_uri(_didA, _game2), 'curation', 0],
      );
      final snap = directory.catalogSnapshot();
      expect(snap.published, 2);
      expect(snap.listed, 1);
    });

    test('a tombstone is not published', () async {
      await apply(1, _didA, _game1, record: _listing('Alpha'));
      await apply(2, _didA, _game1, action: 'delete');
      expect(directory.catalogSnapshot().published, 0);
    });

    test('a game blocked by configuration is excluded', () async {
      blockedGames.add(_uri(_didA, _game1));
      await apply(1, _didA, _game1, record: _listing('Alpha'));
      await apply(2, _didA, _game2, record: _listing('Beta'));
      final snap = directory.catalogSnapshot();
      expect(snap.published, 1);
      expect(snap.eligibleUris, [_uri(_didA, _game2)]);
    });

    test('a paused or expired World is not active, permanent Worlds stay active', () async {
      await apply(1, _didA, _game1, record: _listing('Alpha'));
      for (final (rkey, status, expires) in <(String, String, DateTime?)>[
        ('3kzwaaaaaaaaa', 'paused', now.add(const Duration(hours: 1))),
        ('3kzwbbbbbbbbb', 'active', now.subtract(const Duration(minutes: 1))),
        ('3kzwccccccccc', 'active', null),
      ]) {
        db.execute(
          'INSERT INTO hub_sessions (did, rkey, uri, cid, game_uri, endpoint, template, capacity, '
          'listed, hosting, status, label, created_at, expires_at, indexed_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
          [
            _didA,
            rkey,
            'at://$_didA/$sessionCollection/$rkey',
            'bafy',
            _uri(_didA, _game1),
            null,
            null,
            4,
            1,
            null,
            status,
            null,
            now.toIso8601String(),
            expires?.toIso8601String(),
            now.toIso8601String(),
          ],
        );
      }
      final snap = directory.catalogSnapshot();
      expect(snap.activePublicWorlds, 1);
      expect(snap.worldCapacity, 4);
    });
  });

  group('CatalogRollup', () {
    test('the first tick is a baseline: no history before it', () async {
      await apply(1, _didA, _game1, record: _listing('Alpha'));
      await apply(2, _didB, _game3, record: _listing('Gamma'));
      await tick();
      expect(rollup.baselinedAt, now);
      expect(
        rollup
            .series(AnalyticsMetric.publishedGames, '2026-12-01', '2026-12-03')
            .points
            .map((p) => p.coverage),
        everyElement(AnalyticsCoverage.unavailable),
      );
      final today = rollup
          .series(AnalyticsMetric.publishedGames, '2026-12-03', '2026-12-04')
          .points
          .single;
      expect(today.value, 2);
      expect(today.coverage, AnalyticsCoverage.partial);
      expect(
        store.firstSeenCount(FirstSeenKind.game, '2026-12-03'),
        0,
        reason: 'baseline rows are not new games',
      );
    });

    test(
      'new games after the baseline are counted on their day; a returning one is not',
      () async {
        await apply(1, _didA, _game1, record: _listing('Alpha'));
        await tick(); // baseline, 1 game
        await apply(2, _didB, _game3, record: _listing('Gamma'));
        await apply(3, _didA, _game2, record: _listing('Beta'));
        await tick();
        expect(store.firstSeenCount(FirstSeenKind.game, '2026-12-03'), 2);
        expect(store.firstSeenCount(FirstSeenKind.publisher, '2026-12-03'), 1);

        await apply(4, _didA, _game2, action: 'delete');
        await apply(5, _didA, _game2, record: _listing('Beta'));
        await tick();
        expect(
          store.firstSeenCount(FirstSeenKind.game, '2026-12-03'),
          2,
          reason: 'a revival is not a new game',
        );
      },
    );

    test(
      'releases are counted per day, and a rename is not a release',
      () async {
        await apply(
          1,
          _didA,
          _game1,
          record: _listing('Alpha', build: _build(1)),
        );
        await tick();
        await apply(
          2,
          _didA,
          _game1,
          record: _listing('Alpha Renamed', build: _build(1)),
        );
        await apply(
          3,
          _didA,
          _game1,
          record: _listing('Alpha Renamed', build: _build(2)),
        );
        await tick();
        final s = rollup
            .series(AnalyticsMetric.releases, '2026-12-03', '2026-12-04')
            .points
            .single;
        expect(s.value, 1);
      },
    );

    test(
      'a day closes with its last observed level and complete coverage',
      () async {
        await apply(1, _didA, _game1, record: _listing('Alpha'));
        await tick(); // Dec 3 baseline
        now = DateTime.utc(2026, 12, 3, 18);
        await apply(2, _didA, _game2, record: _listing('Beta'));
        await tick();
        now = DateTime.utc(2026, 12, 4, 0, 2);
        await tick(); // finalizes Dec 3
        final dec3 = store.daily('2026-12-03', AnalyticsMetric.publishedGames)!;
        expect(dec3.value, 2);
        expect(
          dec3.coverage,
          AnalyticsCoverage.partial,
          reason: 'the baseline day is partial',
        );
        final dec4 = store.daily('2026-12-04', AnalyticsMetric.publishedGames)!;
        expect(
          dec4.coverage,
          AnalyticsCoverage.partial,
          reason: 'today is always partial',
        );
      },
    );

    test('a full day after the baseline closes complete', () async {
      await apply(1, _didA, _game1, record: _listing('Alpha'));
      now = DateTime.utc(2026, 12, 2, 23);
      await tick();
      now = DateTime.utc(2026, 12, 3, 12);
      await tick();
      now = DateTime.utc(2026, 12, 4, 0, 1);
      await tick();
      final dec3 = store.daily('2026-12-03', AnalyticsMetric.publishedGames)!;
      expect(dec3.coverage, AnalyticsCoverage.complete);
    });

    test('a missed day is unavailable, not zero', () async {
      await apply(1, _didA, _game1, record: _listing('Alpha'));
      await tick(); // Dec 3
      now = DateTime.utc(2026, 12, 6, 0, 1);
      await tick(); // jumps past Dec 4 and 5 with no ticks
      final dec4 = store.daily('2026-12-04', AnalyticsMetric.publishedGames);
      // Dec 4 and 5 had no observation at all.
      expect(dec4, isNull);
      final series = rollup.series(
        AnalyticsMetric.publishedGames,
        '2026-12-03',
        '2026-12-06',
      );
      expect(series.points.map((p) => p.coverage), [
        AnalyticsCoverage.partial,
        AnalyticsCoverage.unavailable,
        AnalyticsCoverage.unavailable,
      ]);
      expect(series.points[1].value, isNull);
    });

    test(
      'drift between transitions and the catalog resets to the snapshot and flags the day',
      () async {
        await apply(1, _didA, _game1, record: _listing('Alpha'));
        await tick();
        await apply(2, _didA, _game2, record: _listing('Beta'));
        // Simulate a lost transition: remove the outbox row before draining.
        db.execute(
          'DELETE FROM analytics_outbox WHERE seq = (SELECT MAX(seq) FROM analytics_outbox)',
        );
        await tick();
        expect(rollup.lastTick!.reconciled, isFalse);
        expect(rollup.lastTick!.snapshot.published, 2);
        expect(
          store.daily('2026-12-03', AnalyticsMetric.publishedGames)!.coverage,
          AnalyticsCoverage.partial,
        );
        // The next tick agrees again.
        await tick();
        expect(rollup.lastTick!.reconciled, isTrue);
      },
    );

    test('a replayed drain does not double count', () async {
      await apply(1, _didA, _game1, record: _listing('Alpha'));
      await tick();
      await apply(2, _didB, _game3, record: _listing('Gamma'));
      await tick();
      expect(store.firstSeenCount(FirstSeenKind.game, '2026-12-03'), 1);
      // Put the cursor back as if the previous drain had crashed after apply.
      store.setMeta('cursor_seq', '1');
      await tick();
      expect(store.firstSeenCount(FirstSeenKind.game, '2026-12-03'), 1);
    });

    test('state survives a restart', () async {
      await apply(1, _didA, _game1, record: _listing('Alpha'));
      await tick();
      await apply(2, _didA, _game2, record: _listing('Beta'));
      await tick();
      final reopened = CatalogRollup(
        directory: directory,
        store: store,
        now: () => now,
      );
      expect(reopened.baselinedAt, now);
      expect(reopened.current(AnalyticsMetric.publishedGames), 2);
    });

    test(
      'blocks are counted and a later re-delivery is not a new game',
      () async {
        await apply(1, _didA, _game1, record: _listing('Alpha'));
        await apply(2, _didA, _game2, record: _listing('Beta'));
        await tick();
        directory.purgeBlockedGame(_uri(_didA, _game1));
        await tick();
        expect(rollup.current(AnalyticsMetric.publishedGames), 1);
        expect(rollup.lastTick!.reconciled, isTrue);
        // The repository re-delivers; the directory accepts it again.
        await apply(3, _didA, _game1, record: _listing('Alpha'));
        await tick();
        expect(rollup.current(AnalyticsMetric.publishedGames), 2);
        expect(store.firstSeenCount(FirstSeenKind.game, '2026-12-03'), 0);
      },
    );

    test(
      'blocking a DID counts only the games that were still listed',
      () async {
        await apply(1, _didA, _game1, record: _listing('Alpha'));
        await apply(2, _didA, _game2, record: _listing('Beta'));
        await apply(3, _didA, _game3, record: _listing('Gamma'));
        await apply(4, _didA, _game3, action: 'delete');
        await tick();
        expect(rollup.current(AnalyticsMetric.publishedGames), 2);
        directory.purgeBlockedDid(_didA);
        await tick();
        expect(rollup.current(AnalyticsMetric.publishedGames), 0);
        final blocked = rollup
            .series(AnalyticsMetric.blockedGames, '2026-12-03', '2026-12-04')
            .points
            .single
            .value;
        expect(blocked, 2);
        // Derived 3 - 1 (delete) - 2 (block) equals the observed 0, so no
        // drift. Counting the tombstone too would leave it at -1.
        expect(rollup.lastTick!.reconciled, isTrue);
      },
    );
  });

  group('operator analytics query', () {
    test('accepts a known metric, day bucket and a UTC range', () {
      final q = parseAnalyticsQuery({
        'metric': 'published_games',
        'from': '2026-12-01',
        'to': '2026-12-04',
      });
      expect(q.error, isNull);
      expect(q.metric, AnalyticsMetric.publishedGames);
      expect(q.from, '2026-12-01');
      expect(q.to, '2026-12-04');
    });

    test(
      'rejects an unknown metric, a non-day bucket, bad dates, an inverted or too-long range',
      () {
        expect(
          parseAnalyticsQuery({
            'metric': 'nonsense',
            'from': '2026-12-01',
            'to': '2026-12-02',
          }).error,
          contains('metric'),
        );
        expect(
          parseAnalyticsQuery({
            'metric': 'published_games',
            'bucket': 'hour',
            'from': '2026-12-01',
            'to': '2026-12-02',
          }).error,
          contains('bucket'),
        );
        expect(
          parseAnalyticsQuery({
            'metric': 'published_games',
            'from': '2026-13-01',
            'to': '2026-12-02',
          }).error,
          contains('UTC dates'),
        );
        expect(
          parseAnalyticsQuery({
            'metric': 'published_games',
            'from': '2026-02-30',
            'to': '2026-03-02',
          }).error,
          contains('UTC dates'),
        );
        expect(
          parseAnalyticsQuery({
            'metric': 'published_games',
            'from': '',
            'to': '',
          }).error,
          contains('UTC dates'),
        );
        expect(
          parseAnalyticsQuery({
            'metric': 'published_games',
            'from': '2026-12-02',
            'to': '2026-12-02',
          }).error,
          contains('before'),
        );
        expect(
          parseAnalyticsQuery({
            'metric': 'published_games',
            'from': '2025-01-01',
            'to': '2026-12-02',
          }).error,
          contains('400'),
        );
        expect(
          parseAnalyticsQuery({
            'metric': 'published_games',
            'from': '2025-01-01',
            'to': '2026-02-05',
          }).error,
          isNull,
          reason: 'exactly 400 days is allowed',
        );
      },
    );

    test(
      'the series JSON carries coverage and null for gaps, never zero',
      () async {
        await apply(1, _didA, _game1, record: _listing('Alpha'));
        await tick();
        final json = analyticsSeriesJson(
          rollup.series(
            AnalyticsMetric.publishedGames,
            '2026-12-01',
            '2026-12-04',
          ),
        );
        expect(json['scope'], 'installation');
        expect(json['metric'], 'published_games');
        expect(json['unit'], 'count');
        expect(json['source'], 'directory');
        expect(json['bucket'], 'day');
        final points = (json['points'] as List).cast<Map<String, dynamic>>();
        expect(points, hasLength(3));
        expect(points[0]['coverage'], 'unavailable');
        expect(points[0]['value'], isNull);
        expect(points[2]['coverage'], 'partial');
        expect(points[2]['value'], 1);
      },
    );
  });
}
