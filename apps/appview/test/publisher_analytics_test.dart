// The publisher view: a signed-in publisher reads only their own games,
// the browser metrics and the per-game runtime ones, completed UTC days
// only, and small-audience days are withheld. Pure policy functions plus
// the rollup they read from — socket-free, in-memory SQLite, injected clock.
import 'package:devolve_node/devolve_node.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

const _did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
const _otherDid = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
const _rkey = '3kzaaaaaaaaaa';
const _game = 'at://$_did/gg.devolve.game.catalog/$_rkey';
const _otherGame = 'at://$_otherDid/gg.devolve.game.catalog/$_rkey';
final _now = DateTime.utc(2026, 12, 4, 12);
const _today = '2026-12-04';

AnalyticsPoint _point(
  String day, {
  int? value,
  AnalyticsCoverage coverage = AnalyticsCoverage.complete,
}) => (
  start: parseAnalyticsDay(day)!,
  value: value,
  coverage: coverage,
);

/// A series with one point per day, for the suppression tests.
AnalyticsSeries _series(
  List<AnalyticsPoint> points, {
  AnalyticsMetric metric = AnalyticsMetric.launches,
}) => (
  metric: metric,
  unit: metric.unit,
  source: 'browser',
  asOf: _now,
  game: _game,
  points: points,
);

PlayDailyRow _playRow(String game, int launches) => (
  game: game,
  launches: launches,
  loaded: launches,
  plays: launches,
  failed: 0,
  unresolved: 0,
  hist: List<int>.filled(AnalyticsStore.loadBucketsMs.length + 1, 0),
  coverage: AnalyticsCoverage.partial,
);

void main() {
  group('suppressSmallAudience', () {
    test('keeps a day at or above the minimum', () {
      final out = suppressSmallAudience(
        _series([_point('2026-12-01', value: 5)]),
        audienceOn: (_) => 5,
      );
      expect(out.points.single.value, 5);
      expect(out.points.single.coverage, AnalyticsCoverage.complete);
    });

    test('withholds a day below the minimum', () {
      final out = suppressSmallAudience(
        _series([_point('2026-12-01', value: 4)]),
        audienceOn: (_) => 4,
      );
      expect(out.points.single.value, isNull);
      expect(out.points.single.coverage, AnalyticsCoverage.suppressed);
    });

    test('leaves a day with no summary as unavailable, not suppressed', () {
      final out = suppressSmallAudience(
        _series([_point('2026-12-01', coverage: AnalyticsCoverage.unavailable)]),
        audienceOn: (_) => null,
      );
      expect(out.points.single.value, isNull);
      expect(out.points.single.coverage, AnalyticsCoverage.unavailable);
    });

    test('applies the same rule to every metric on the day it hides', () {
      // The threshold is on launches, so a hidden launches day hides
      // failed_launches on the same day too: otherwise the visible metric
      // would reveal the hidden one by subtraction.
      for (final metric in AnalyticsMetric.values.where(isPublisherMetric)) {
        final out = suppressSmallAudience(
          _series([
            _point('2026-12-01', value: 1),
          ], metric: metric),
          audienceOn: (_) => 4,
        );
        expect(out.points.single.coverage, AnalyticsCoverage.suppressed,
            reason: metric.wireValue);
        expect(out.points.single.value, isNull, reason: metric.wireValue);
      }
    });

    test('decides each day on its own', () {
      final out = suppressSmallAudience(
        _series([
          _point('2026-12-01', value: 9),
          _point('2026-12-02', value: 3),
          _point('2026-12-03', value: 7),
        ]),
        audienceOn: (start) => switch (analyticsDay(start)) {
          '2026-12-01' => 9,
          '2026-12-02' => 3,
          _ => 7,
        },
      );
      expect([for (final p in out.points) p.coverage], [
        AnalyticsCoverage.complete,
        AnalyticsCoverage.suppressed,
        AnalyticsCoverage.complete,
      ]);
      expect([for (final p in out.points) p.value], [9, null, 7]);
    });

    test('keeps the series envelope intact', () {
      final out = suppressSmallAudience(
        _series([_point('2026-12-01', value: 2)]),
        audienceOn: (_) => 2,
      );
      expect(out.metric, AnalyticsMetric.launches);
      expect(out.unit, 'count');
      expect(out.source, 'browser');
      expect(out.game, _game);
      expect(out.asOf, _now);
    });
  });

  group('isPublisherMetric', () {
    test('allows the browser metrics and the per-game runtime ones', () {
      expect(isPublisherMetric(AnalyticsMetric.launches), isTrue);
      expect(isPublisherMetric(AnalyticsMetric.plays), isTrue);
      expect(isPublisherMetric(AnalyticsMetric.failedLaunches), isTrue);
      expect(isPublisherMetric(AnalyticsMetric.playLoadP95), isTrue);
      // World-level runtime metrics are attributed per game.
      expect(isPublisherMetric(AnalyticsMetric.occupiedWorlds), isTrue);
      expect(isPublisherMetric(AnalyticsMetric.worldsUsed), isTrue);
      expect(isPublisherMetric(AnalyticsMetric.connectedSlots), isTrue);
      expect(isPublisherMetric(AnalyticsMetric.peakSlots), isTrue);
      // The two account metrics are attributed per game through
      // `accountGames` (step 2).
      expect(isPublisherMetric(AnalyticsMetric.connectedAccounts), isTrue);
      expect(isPublisherMetric(AnalyticsMetric.activeAccounts), isTrue);
      // Installation-wide, never a publisher's.
      expect(isPublisherMetric(AnalyticsMetric.publishedGames), isFalse);
      expect(isPublisherMetric(AnalyticsMetric.blockedGames), isFalse);
      expect(isPublisherMetric(AnalyticsMetric.newGames), isFalse);
    });
  });

  group('publisherAnalytics', () {
    late Database db;
    late GameDirectory directory;
    late AnalyticsStore store;
    late CatalogRollup rollup;

    setUp(() {
      db = sqlite3.openInMemory();
      directory = GameDirectory(db, source: 'http://pds.test', now: () => _now);
      store = AnalyticsStore.inMemory(now: () => _now);
      rollup = CatalogRollup(
        directory: directory,
        store: store,
        now: () => _now,
      );
      // Three days for the publisher's game: 8 launches, 3 launches, none.
      store.writePlayDaily('2026-12-01', _playRow(_game, 8));
      store.writePlayDaily('2026-12-02', _playRow(_game, 3));
      // Another publisher's game, which must never be visible.
      store.writePlayDaily('2026-12-01', _playRow(_otherGame, 40));
    });

    tearDown(() {
      store.close();
      db.dispose();
    });

    PublisherAnalytics ask(
      Map<String, String> params, {
      String publisherDid = _did,
    }) => publisherAnalytics(
      rollup: rollup,
      publisherDid: publisherDid,
      params: params,
      today: _today,
    );

    test('serves a completed day above the minimum', () {
      final out = ask({
        'metric': 'launches',
        'from': '2026-12-01',
        'to': '2026-12-02',
        'game': _game,
      });
      expect(out.status, 200);
      final series = out.series!;
      expect(series.game, _game);
      expect(series.metric, AnalyticsMetric.launches);
      expect(series.source, 'browser');
      expect(series.points.single.value, 8);
      expect(series.points.single.coverage, AnalyticsCoverage.partial);
    });

    test('withholds a day below the minimum launches', () {
      final out = ask({
        'metric': 'launches',
        'from': '2026-12-02',
        'to': '2026-12-03',
        'game': _game,
      });
      expect(out.status, 200);
      expect(out.series!.points.single.value, isNull);
      expect(out.series!.points.single.coverage, AnalyticsCoverage.suppressed);
    });

    test('withholds a different metric on a day with too few launches', () {
      final out = ask({
        'metric': 'plays',
        'from': '2026-12-02',
        'to': '2026-12-03',
        'game': _game,
      });
      expect(out.series!.points.single.coverage, AnalyticsCoverage.suppressed);
      expect(out.series!.points.single.value, isNull);
    });

    test('a day with no reports stays unavailable, not suppressed', () {
      final out = ask({
        'metric': 'launches',
        'from': '2026-12-03',
        'to': '2026-12-04',
        'game': _game,
      });
      expect(out.series!.points.single.value, isNull);
      expect(out.series!.points.single.coverage, AnalyticsCoverage.unavailable);
    });

    test('refuses another publisher\'s game identically to a non-existent one',
        () {
      final other = ask({
        'metric': 'launches',
        'from': '2026-12-01',
        'to': '2026-12-02',
        'game': _otherGame,
      });
      final unknown = ask({
        'metric': 'launches',
        'from': '2026-12-01',
        'to': '2026-12-02',
        'game': 'at://$_otherDid/gg.devolve.game.catalog/3kzbbbbbbbbbb',
      });
      expect(other.status, 403);
      expect(other.code, 'forbidden');
      expect(other.series, isNull);
      expect(unknown.status, 403);
      expect(unknown.code, other.code);
      expect(unknown.message, other.message);
    });

    test('refuses a catalog metric: installation-wide, not a publisher\'s', () {
      final out = ask({
        'metric': 'published_games',
        'from': '2026-12-01',
        'to': '2026-12-02',
      });
      expect(out.status, 400);
      expect(out.code, 'invalid_request');
    });

    test('serves an account-based runtime metric per game (step 2)', () {
      // A day with six distinct accounts is above the audience minimum.
      store.writeRuntimeGameDaily(
        '2026-12-01',
        _game,
        AnalyticsMetric.activeAccounts,
        6,
        AnalyticsCoverage.complete,
      );
      final out = ask({
        'metric': 'active_accounts',
        'from': '2026-12-01',
        'to': '2026-12-02',
        'game': _game,
      });
      expect(out.status, 200);
      expect(out.series!.source, 'runtime');
      expect(out.series!.points.single.value, 6);
      expect(out.series!.points.single.coverage, AnalyticsCoverage.complete);
    });

    test('serves a world-level runtime metric per game, source runtime', () {
      store.writeRuntimeGameDaily(
        '2026-12-01',
        _game,
        AnalyticsMetric.worldsUsed,
        3,
        AnalyticsCoverage.complete,
      );
      // Six distinct accounts is above the audience minimum.
      store.writeRuntimeGameDaily(
        '2026-12-01',
        _game,
        AnalyticsMetric.activeAccounts,
        6,
        AnalyticsCoverage.complete,
      );
      final out = ask({
        'metric': 'worlds_used',
        'from': '2026-12-01',
        'to': '2026-12-02',
        'game': _game,
      });
      expect(out.status, 200);
      expect(out.series!.source, 'runtime');
      expect(out.series!.game, _game);
      expect(out.series!.points.single.value, 3);
      expect(out.series!.points.single.coverage, AnalyticsCoverage.complete);
    });

    test('a small-audience runtime day is withheld like a browser one', () {
      store.writeRuntimeGameDaily(
        '2026-12-01',
        _game,
        AnalyticsMetric.worldsUsed,
        2,
        AnalyticsCoverage.complete,
      );
      // Two distinct accounts is under the minimum of five.
      store.writeRuntimeGameDaily(
        '2026-12-01',
        _game,
        AnalyticsMetric.activeAccounts,
        2,
        AnalyticsCoverage.complete,
      );
      final out = ask({
        'metric': 'worlds_used',
        'from': '2026-12-01',
        'to': '2026-12-02',
        'game': _game,
      });
      expect(out.status, 200);
      expect(out.series!.points.single.coverage, AnalyticsCoverage.suppressed);
      expect(out.series!.points.single.value, isNull);
    });

    test('a runtime day with no sample stays unavailable, not suppressed', () {
      final out = ask({
        'metric': 'worlds_used',
        'from': '2026-12-01',
        'to': '2026-12-02',
        'game': _game,
      });
      expect(out.status, 200);
      expect(out.series!.points.single.value, isNull);
      expect(out.series!.points.single.coverage, AnalyticsCoverage.unavailable);
    });

    test('a request without a game is refused', () {
      final out = ask({'metric': 'launches', 'from': '2026-12-01', 'to': '2026-12-02'});
      expect(out.status, 400);
    });

    test('clamps the range to completed days and never serves today', () {
      // 2026-12-04 is today: the last point is 2026-12-03.
      final out = ask({
        'metric': 'launches',
        'from': '2026-12-01',
        'to': '2026-12-05',
        'game': _game,
      });
      expect(out.status, 200);
      expect([for (final p in out.series!.points) analyticsDay(p.start)], [
        '2026-12-01',
        '2026-12-02',
        '2026-12-03',
      ]);
    });

    test('a range of only today answers with no points', () {
      final out = ask({
        'metric': 'launches',
        'from': '2026-12-04',
        'to': '2026-12-05',
        'game': _game,
      });
      expect(out.status, 200);
      expect(out.series!.points, isEmpty);
    });

    test('a malformed date or unknown metric is a 400', () {
      expect(
        ask({'metric': 'launches', 'from': 'nope', 'to': '2026-12-02', 'game': _game})
            .status,
        400,
      );
      expect(
        ask({'metric': 'nope', 'from': '2026-12-01', 'to': '2026-12-02', 'game': _game})
            .status,
        400,
      );
    });
  });
}
