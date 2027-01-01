/// Turns stored play events into per-day, per-game summaries.
///
/// Runs inside [CatalogRollup]'s tick, after the catalog work. Each pass:
///
/// 1. Rebuilds today's summary for every game with events today, from the
///    events themselves. Nothing is accumulated between ticks, so the
///    summary cannot drift from the events it describes.
/// 2. Ages out launches: a `launch` with no `play` or `failed` more than
///    [AnalyticsStore.playUnresolvedAfter] after it was received is counted
///    as unresolved, and stops being expected to resolve.
/// 3. Finalizes yesterday (if it closed since the last pass) with its
///    coverage settled, and prunes raw events past retention.
///
/// A launch belongs to the UTC day its `launch` event was received. Later
/// events for the same launch are counted on that day, never on the day
/// they arrived, so a launch at 23:59:59 that plays at 00:00:03 is one
/// launch on the first day.
library;

import 'analytics.dart';

/// What the last pass did.
typedef PlayTick = ({
  /// Days whose summaries were finalized on this pass.
  List<String> finalized,
  /// Summaries (re)written on this pass.
  int rewritten,
});

final class PlayRollup {
  PlayRollup({
    required AnalyticsStore store,
    DateTime Function()? now,
    this.log,
    // The public parameter is `store:`; the field is private, so an
    // initializing formal would have to expose it. Named parameters cannot
    // be private.
    // ignore: prefer_initializing_formals
  }) : _store = store,
       _now = now ?? DateTime.now;

  final AnalyticsStore _store;
  final DateTime Function() _now;
  final void Function(String message)? log;

  PlayTick? lastTick;

  /// One pass. [today] is the current UTC day so the caller and the
  /// catalog rollup agree on the boundary.
  void tick(String today) {
    final now = _now().toUtc();

    // 1. Today's summaries, from events.
    var rewritten = 0;
    for (final summary in summarize(_store.playEventsForDay(today), now: now)) {
      _store.writePlayDaily(today, summary);
      rewritten++;
    }

    // 2. Finalize every day that closed since the last pass, from its
    //    events, which are still within the 24-hour retention window.
    //    On the first pass nothing has been finalized. It starts from the
    //    day before the earliest day that has events, or the day before
    //    today when there are none: a node that received events before
    //    its first tick still summarizes them, and no day without events
    //    is ever invented.
    final finalized = <String>[];
    var lastFinalized = _store.meta(_lastFinalizedKey);
    if (lastFinalized == null) {
      // Nothing has been finalized yet: start from the day before the
      // earliest day with events, so that day is the first candidate.
      lastFinalized = yesterday(_store.earliestPlayEventDay() ?? today);
      _store.setMeta(_lastFinalizedKey, lastFinalized);
    }
    {
      var day = nextAnalyticsDay(lastFinalized);
      var guard = 0;
      while (day.compareTo(today) < 0 && guard < 100_000) {
        _finalize(day, now);
        finalized.add(day);
        day = nextAnalyticsDay(day);
        guard++;
      }
      if (finalized.isNotEmpty) {
        _store.setMeta(_lastFinalizedKey, finalized.last);
      }
    }

    // 3. Prune.
    _store.prunePlayEvents();

    lastTick = (finalized: finalized, rewritten: rewritten);
  }

  /// Marks every launch in [events] that cannot resolve anymore as
  /// unresolved, and returns one summary per game.
  ///
  /// A launch is unresolved when it has no `play` or `failed` and was
  /// received more than [AnalyticsStore.playUnresolvedAfter] before [now].
  /// A launch younger than that is still open and counted in none of the
  /// outcome columns: it will resolve on a later tick or age out here.
  static List<PlayDailyRow> summarize(
    List<PlayEventRow> events, {
    required DateTime now,
  }) {
    final byGame = <String, Map<String, List<PlayEventRow>>>{};
    for (final e in events) {
      byGame.putIfAbsent(e.game, () => {}).putIfAbsent(e.launch, () => []).add(e);
    }
    final out = <PlayDailyRow>[];
    for (final entry in byGame.entries) {
      var launches = 0, loaded = 0, plays = 0, failed = 0, unresolved = 0;
      final hist = List<int>.filled(AnalyticsStore.loadBucketsMs.length + 1, 0);
      for (final launchEvents in entry.value.values) {
        // The launch event dates the launch. A later event for a launch
        // whose `launch` was pruned or never arrived still counts toward
        // its outcomes, but cannot itself be dated here: the day is fixed
        // by the query, so it belongs to this day regardless.
        final launch = launchEvents.firstWhere(
          (e) => e.kind == PlayEventKind.launch,
          orElse: () => launchEvents.first,
        );
        launches++;
        var hasLoaded = false, hasPlay = false, hasFailed = false;
        for (final e in launchEvents) {
          switch (e.kind) {
            case PlayEventKind.launch:
              break;
            case PlayEventKind.loaded:
              hasLoaded = true;
              final ms = e.loadMs;
              if (ms != null) hist[AnalyticsStore.loadBucket(ms)]++;
            case PlayEventKind.play:
              hasPlay = true;
            case PlayEventKind.failed:
              hasFailed = true;
          }
        }
        if (hasLoaded) loaded++;
        if (hasPlay) plays++;
        if (hasFailed) failed++;
        if (!hasPlay && !hasFailed) {
          final age = now.difference(launch.received);
          if (age > AnalyticsStore.playUnresolvedAfter) unresolved++;
        }
      }
      out.add((
        game: entry.key,
        launches: launches,
        loaded: loaded,
        plays: plays,
        failed: failed,
        unresolved: unresolved,
        hist: hist,
        coverage: AnalyticsCoverage.partial,
      ));
    }
    return out..sort((a, b) => a.game.compareTo(b.game));
  }

  void _finalize(String day, DateTime now) {
    final summaries = summarize(_store.playEventsForDay(day), now: now);
    for (final summary in summaries) {
      _store.writePlayDaily(
        day,
        (
          game: summary.game,
          launches: summary.launches,
          loaded: summary.loaded,
          plays: summary.plays,
          failed: summary.failed,
          unresolved: summary.unresolved,
          hist: summary.hist,
          // Browser counts describe reports received. The collector was up
          // for the day if it received anything at all; nothing here can
          // know about the browsers that never reported, so the day is
          // `complete` in the only sense available: no known gaps.
          coverage: AnalyticsCoverage.complete,
        ),
      );
    }
  }

  static const _lastFinalizedKey = 'play_last_finalized_day';

  /// Launches reported for [game] on [day], or null when there is no
  /// summary for that day at all. Used by the publisher view to decide
  /// whether a day's audience is large enough to show.
  int? launchesOn(AnalyticsDay day, String game) =>
      _store.playDaily(day, game)?.launches;

  /// The per-game series for [metric] over [from] (inclusive) to [to]
  /// (exclusive). Days with no summary for this game are `unavailable`,
  /// never zero: no report is not the same as a reported zero.
  AnalyticsSeries series(
    AnalyticsMetric metric,
    String game,
    AnalyticsDay from,
    AnalyticsDay to,
  ) {
    final points = <AnalyticsPoint>[];
    for (final day in analyticsDays(from, to)) {
      final row = _store.playDaily(day, game);
      points.add((
        start: parseAnalyticsDay(day)!,
        value: row == null ? null : _value(metric, row),
        coverage: row?.coverage ?? AnalyticsCoverage.unavailable,
      ));
    }
    return (
      metric: metric,
      unit: metric.unit,
      source: 'browser',
      asOf: _now().toUtc(),
      game: game,
      points: points,
    );
  }

  /// The value of [metric] for a stored summary. `playLoadP95` is read
  /// from the histogram: the first bucket whose cumulative count reaches
  /// 95% of the samples, reported at that bucket's upper bound. With no
  /// samples it is null, not zero.
  static int? _value(AnalyticsMetric metric, PlayDailyRow row) =>
      switch (metric) {
        AnalyticsMetric.launches => row.launches,
        AnalyticsMetric.loadedFrames => row.loaded,
        AnalyticsMetric.plays => row.plays,
        AnalyticsMetric.failedLaunches => row.failed,
        AnalyticsMetric.unresolvedLaunches => row.unresolved,
        AnalyticsMetric.playLoadP95 => percentile(row.hist, 0.95),
        _ => null,
      };

  /// The bucket bound at which [fraction] of the samples have landed, or
  /// null with no samples. The last bucket's bound is the collector's
  /// duration cap; samples above it (there should be none, the codec
  /// rejects them) count toward the total.
  static int? percentile(List<int> hist, double fraction) {
    final total = hist.fold<int>(0, (a, b) => a + b);
    if (total == 0) return null;
    final target = (total * fraction).ceil();
    var seen = 0;
    for (var i = 0; i < hist.length; i++) {
      seen += hist[i];
      if (seen >= target) {
        final bounds = AnalyticsStore.loadBucketsMs;
        return i < bounds.length ? bounds[i] : playMaxDurationMs;
      }
    }
    return playMaxDurationMs;
  }

  static String yesterday(String day) => analyticsDay(
    parseAnalyticsDay(day)!.subtract(const Duration(days: 1)),
  );
}
