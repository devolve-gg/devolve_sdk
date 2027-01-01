/// Turns received runtime samples into installation-wide daily summaries.
///
/// Runs inside [CatalogRollup]'s tick, after the catalog and play work.
/// Each pass:
///
/// 1. Records the live installation totals as a per-minute level, so a
///    closed day's final value is looked up rather than assumed.
/// 2. Writes today's daily rows: distinct accounts and Worlds seen so far
///    today (from the day's key sets), and the peak simultaneous slots.
/// 3. Finalizes every day that closed since the last pass, from its stored
///    keys and boundaries.
/// 4. Prunes receipt keys and live rows for sources that have gone stale,
///    and the previous day's pseudonym secret.
///
/// A day with no runtime sample at all gets no rows: the API serves it as
/// `unavailable`, never zero. A fresh source that reported an empty sample
/// is a real zero and is written as one.
library;

import 'analytics.dart';

/// How long a source may go without a report before it leaves the live
/// counts. Longer than three 15-second sample periods, so one dropped
/// report does not flap the live numbers.
const runtimeStaleAfter = Duration(seconds: 45);

final class RuntimeRollup {
  RuntimeRollup({
    required AnalyticsStore store,
    DateTime Function()? now,
    this.log,
    this.expectedSources,
    // The public parameter is `store:`; the field is private, so an
    // initializing formal would have to expose it. Named parameters cannot
    // be private.
    // ignore: prefer_initializing_formals
  }) : _store = store,
       _now = now ?? DateTime.now;

  final AnalyticsStore _store;
  final DateTime Function() _now;
  final void Function(String message)? log;

  /// The runtime sources a day is expected to hear from
  /// (`hub.analytics.runtimeNodes`). Null means the installation does not
  /// say, so a closed day is `complete` whenever it was observed at all —
  /// the behaviour before the setting existed. With a list, a closed day is
  /// `complete` only when every one of them reported that day; a day only
  /// some of them reported is `partial`, so a runtime that was down is
  /// visible as missing coverage instead of passing for a low, complete day.
  final Set<String>? expectedSources;

  static const _lastFinalizedKey = 'runtime_last_finalized_day';

  /// The last tick, for tests and logging.
  ({List<String> finalized, bool live})? lastTick;

  /// One pass. [today] is the current UTC day so the caller and the catalog
  /// rollup agree on the boundary. [at] overrides the clock for tests.
  void tick(String today, {DateTime? at}) {
    final now = (at ?? _now()).toUtc();

    // 1. Live totals as a per-minute level. Null live means no fresh
    //    source: unknown, and nothing is recorded for the level.
    final live = _store.runtimeLive(now, staleAfter: runtimeStaleAfter);
    if (live != null) {
      _store.writeRuntimeLevel(
        now,
        accounts: live.accounts,
        worlds: live.occupiedWorlds,
        slots: live.slots,
      );
    }

    // 2. Today's rows: distinct counts so far today, and the peak boundary.
    _writeDay(today, finalize: false);
    // Per-game rows and per-minute live levels, for the games the runtime
    // attributed a World to. A game with no fresh source has no level.
    for (final game in _store.runtimeGamesOnDay(today)) {
      _writeGameDay(today, game, finalize: false);
    }
    for (final game in _store.runtimeLiveGames(now, staleAfter: runtimeStaleAfter)) {
      final liveGame = _store.runtimeGameLive(
        game,
        now,
        staleAfter: runtimeStaleAfter,
      );
      if (liveGame != null) {
        _store.writeRuntimeGameLevel(
          now,
          game,
          worlds: liveGame.occupiedWorlds,
          slots: liveGame.slots,
          accounts: liveGame.accounts,
        );
      }
    }

    // 3. Finalize every day that closed since the last pass. On the first
    //    pass, seed from the day before the earliest day with a sample, so
    //    the first data day is finalized rather than skipped.
    final finalized = <String>[];
    var lastFinalized = _store.meta(_lastFinalizedKey);
    if (lastFinalized == null) {
      final earliest = _store.earliestRuntimeDay() ?? today;
      lastFinalized = PlayRollup.yesterday(earliest);
      _store.setMeta(_lastFinalizedKey, lastFinalized);
    }
    {
      var day = nextAnalyticsDay(lastFinalized);
      var guard = 0;
      var lastDone = lastFinalized;
      while (day.compareTo(today) < 0 && guard < 100_000) {
        if (_finalize(day)) finalized.add(day);
        lastDone = day;
        day = nextAnalyticsDay(day);
        guard++;
      }
      if (lastDone != lastFinalized) {
        _store.setMeta(_lastFinalizedKey, lastDone);
      }
    }

    // 4. Prune.
    _store.pruneRuntime(now, staleAfter: runtimeStaleAfter);
    _store.pruneRuntimeDayKeys(today);

    lastTick = (finalized: finalized, live: live != null);
  }

  /// The coverage for a day that has ended: `complete` only when every
  /// expected source reported it, `partial` otherwise. Unconfigured means
  /// any observation is complete, as before.
  ///
  /// Reads the boundary rows, which survive only 48 hours: this is for the
  /// finalize pass, run as soon as a day closes. Reading an old day back
  /// goes through [_closedCoverageRead] instead.
  AnalyticsCoverage _closedCoverage(AnalyticsDay day) {
    final expected = expectedSources;
    if (expected == null) return AnalyticsCoverage.complete;
    if (expected.isEmpty) return AnalyticsCoverage.complete;
    return _store.runtimeSourcesOnDay(day).containsAll(expected)
        ? AnalyticsCoverage.complete
        : AnalyticsCoverage.partial;
  }

  /// The coverage a finalized day ended up with. The day row written at
  /// finalize already carries the verdict, so an old day reads back what it
  /// was, not what decaying boundary rows would now say. A closed day with
  /// no row was never observed: the caller only reaches here with a value,
  /// so this is the pre-existing `complete`.
  AnalyticsCoverage _closedCoverageRead(AnalyticsDay day, {String? game}) {
    final row = game == null
        ? _store.runtimeDaily(day, AnalyticsMetric.activeAccounts)
        : _store.runtimeGameDaily(day, game, AnalyticsMetric.activeAccounts);
    return row?.coverage ?? AnalyticsCoverage.complete;
  }

  void _writeDay(AnalyticsDay day, {required bool finalize}) {
    if (!_store.runtimeObservedDay(day)) return;
    final coverage = finalize
        ? _closedCoverage(day)
        : AnalyticsCoverage.partial;
    _store.writeRuntimeDaily(
      day,
      AnalyticsMetric.activeAccounts,
      _store.runtimeSeenCount(day, 'account'),
      coverage,
      finalize: finalize,
    );
    _store.writeRuntimeDaily(
      day,
      AnalyticsMetric.worldsUsed,
      _store.runtimeSeenCount(day, 'world'),
      coverage,
      finalize: finalize,
    );
    _store.writeRuntimeDaily(
      day,
      AnalyticsMetric.peakSlots,
      _store.peakRuntimeSlots(day),
      coverage,
      finalize: finalize,
    );
  }

  /// Per-game day rows for the metrics the runtime attributes per game:
  /// `worlds_used`, `active_accounts`, `peak_slots`, and the two live levels
  /// (`occupied_worlds`, `connected_accounts`, `connected_slots`, which are
  /// recorded per minute, not written here).
  void _writeGameDay(AnalyticsDay day, String game, {required bool finalize}) {
    if (!_store.runtimeGameObservedDay(day, game)) return;
    final coverage = finalize
        ? _closedCoverage(day)
        : AnalyticsCoverage.partial;
    _store.writeRuntimeGameDaily(
      day,
      game,
      AnalyticsMetric.worldsUsed,
      _store.runtimeGameWorldsUsed(day, game),
      coverage,
      finalize: finalize,
    );
    _store.writeRuntimeGameDaily(
      day,
      game,
      AnalyticsMetric.activeAccounts,
      _store.runtimeGameAccountsSeen(day, game),
      coverage,
      finalize: finalize,
    );
    _store.writeRuntimeGameDaily(
      day,
      game,
      AnalyticsMetric.peakSlots,
      _store.peakRuntimeGameSlots(day, game),
      coverage,
      finalize: finalize,
    );
  }

  bool _finalize(AnalyticsDay day) {
    if (!_store.runtimeObservedDay(day)) return false;
    _writeDay(day, finalize: true);
    for (final game in _store.runtimeGamesOnDay(day)) {
      _writeGameDay(day, game, finalize: true);
    }
    return true;
  }

  /// The audience signal for [game] on [day]: the day's distinct accounts,
  /// read from the stored day row so it survives past the 48-hour boundary
  /// retention. This is the design's "five distinct accounts" threshold,
  /// now that the sample carries per-game account keys.
  ///
  /// Null when the day has no per-game row at all, so a day nothing was
  /// observed on stays `unavailable` rather than being called small. A day
  /// observed with no accounts (a World used between samples, no connected
  /// peer ever seen) reads 0 and is withheld.
  int? gameAudience(AnalyticsDay day, String game) {
    final row = _store.runtimeGameDaily(
      day,
      game,
      AnalyticsMetric.activeAccounts,
    );
    if (row == null) return null;
    return row.value ?? 0;
  }

  /// The per-game series for one of the world-level runtime [metric]s over
  /// [from] (inclusive) to [to] (exclusive), for the publisher view. Days
  /// with no sample for [game] are `unavailable`, never zero.
  ///
  /// The live metrics (`occupied_worlds`, `connected_slots`) report the last
  /// per-game level recorded during the day; `worlds_used` and `peak_slots`
  /// are the day rows. The account-based runtime metrics have no per-game
  /// series — they are not attributed to a game.
  AnalyticsSeries gameSeries(
    AnalyticsMetric metric,
    String game,
    AnalyticsDay from,
    AnalyticsDay to,
  ) {
    final today = analyticsDay(_now().toUtc());
    final points = <AnalyticsPoint>[];
    for (final day in analyticsDays(from, to)) {
      if (metric.isLive) {
        final level = _store.runtimeGameLevelAtEndOf(day, game);
        final value = level == null
            ? null
            : metric == AnalyticsMetric.occupiedWorlds
            ? level.worlds
            : metric == AnalyticsMetric.connectedSlots
            ? level.slots
            : metric == AnalyticsMetric.connectedAccounts
            ? level.accounts
            : null;
        points.add((
          start: parseAnalyticsDay(day)!,
          value: value,
          coverage: value == null
              ? AnalyticsCoverage.unavailable
              : day == today
              ? AnalyticsCoverage.partial
              : _closedCoverageRead(day, game: game),
        ));
        continue;
      }
      final row = _store.runtimeGameDaily(day, game, metric);
      points.add((
        start: parseAnalyticsDay(day)!,
        value: row?.value,
        coverage: row?.coverage ?? AnalyticsCoverage.unavailable,
      ));
    }
    return (
      metric: metric,
      unit: metric.unit,
      source: 'runtime',
      asOf: _now().toUtc(),
      game: game,
      points: points,
    );
  }

  /// The installation-wide series for a runtime [metric] over [from]
  /// (inclusive) to [to] (exclusive). Days with no runtime sample are
  /// `unavailable`, never zero.
  ///
  /// The three live metrics (`connected_accounts`, `occupied_worlds`,
  /// `connected_slots`) report the last level recorded before the day
  /// ended: for today that is the latest live sample, so they stay current;
  /// for a closed day it is the value the day closed at. `unavailable` when
  /// no level was ever recorded for the day.
  AnalyticsSeries series(
    AnalyticsMetric metric,
    AnalyticsDay from,
    AnalyticsDay to,
  ) {
    final today = analyticsDay(_now().toUtc());
    final points = <AnalyticsPoint>[];
    for (final day in analyticsDays(from, to)) {
      if (metric.isLive) {
        final level = _store.runtimeLevelAtEndOf(day);
        final value = level == null ? null : metric.liveValue(level);
        points.add((
          start: parseAnalyticsDay(day)!,
          value: value,
          coverage: value == null
              ? AnalyticsCoverage.unavailable
              : day == today
              ? AnalyticsCoverage.partial
              : _closedCoverageRead(day),
        ));
        continue;
      }
      final row = _store.runtimeDaily(day, metric);
      points.add((
        start: parseAnalyticsDay(day)!,
        value: row?.value,
        coverage: row?.coverage ?? AnalyticsCoverage.unavailable,
      ));
    }
    return (
      metric: metric,
      unit: metric.unit,
      source: 'runtime',
      asOf: _now().toUtc(),
      game: null,
      points: points,
    );
  }
}
