import 'dart:async';

import '../directory.dart';
import 'analytics.dart';

/// The catalog's levels at one observation.
typedef CatalogLevel = ({
  int published,
  int listed,
  int publishers,
  int worlds,
  int capacity,
});

/// Turns catalog transitions into day-by-day counts.
///
/// Runs on a timer (and on demand in tests). Each tick:
///
/// 1. Drains the directory's outbox by sequence into [AnalyticsStore]:
///    first-seen keys, and the day's event counts.
/// 2. Takes a snapshot of the eligible catalog, stores the World part, and
///    records the level metrics for today.
/// 3. Reconciles: the baseline plus the drained transitions should equal the
///    snapshot. When they don't, the snapshot wins for the current value,
///    the running total is reset to it, and today is marked `partial`.
///    Past days are never rewritten.
/// 4. Finalizes every UTC day that has closed since the last pass.
///
/// Before the baseline (the first tick after installation) there is no
/// history, and none is invented: days before it are `unavailable`.
final class CatalogRollup {
  CatalogRollup({
    required GameDirectory directory,
    required AnalyticsStore store,
    DateTime Function()? now,
    this.interval = const Duration(minutes: 5),
    this.log,
    Set<String>? runtimeNodes,
    // The public parameters are `directory:` and `store:`; the fields are
    // private, so an initializing formal would have to expose them. Named
    // parameters cannot be private.
    // ignore: prefer_initializing_formals
  }) : _directory = directory,
       // ignore: prefer_initializing_formals
       _store = store,
       _now = now ?? directory.now,
       // ignore: prefer_initializing_formals
       _runtimeNodes = runtimeNodes {
    final baseline = _store.meta(_baselineKey);
    if (baseline != null) {
      _baselinedAt = DateTime.tryParse(baseline);
      _baselinePublished = int.tryParse(
        _store.meta(_baselinePublishedKey) ?? '',
      );
      _deltaPublished = int.tryParse(_store.meta(_deltaKey) ?? '') ?? 0;
      _lastFinalized = _store.meta(_lastFinalizedKey);
      _level = _restoreLevel();
      _partialDays.addAll(_readPartialDays());
    }
  }

  /// Rebuilds the last observed level from the per-tick tables.
  CatalogLevel? _restoreLevel() {
    final level = _store.latestLevel();
    if (level == null) return null;
    final worlds = _store.latestWorldSnapshot();
    return (
      published: level.published,
      listed: level.listed,
      publishers: level.publishers,
      worlds: worlds?.worlds ?? 0,
      capacity: worlds?.capacity ?? 0,
    );
  }

  static const _baselineKey = 'baseline_at';
  static const _baselinePublishedKey = 'baseline_published';
  static const _deltaKey = 'delta_published';
  static const _lastFinalizedKey = 'last_finalized_day';
  static const _partialKey = 'partial_days';
  static const _countPrefix = 'count:';

  final GameDirectory _directory;
  final AnalyticsStore _store;
  final DateTime Function() _now;
  final Duration interval;
  final void Function(String message)? log;
  final Set<String>? _runtimeNodes;

  /// Play summaries, run on the same tick.
  late final PlayRollup _play = PlayRollup(store: _store, now: _now, log: log);
  PlayRollup get play => _play;

  /// Runtime summaries, run on the same tick. The expected runtime sources
  /// come from `hub.analytics.runtimeNodes`, so a closed day with a missing
  /// runtime reads `partial` instead of a complete-looking low day.
  late final RuntimeRollup _runtime = RuntimeRollup(
    store: _store,
    now: _now,
    log: log,
    expectedSources: _runtimeNodes,
  );
  RuntimeRollup get runtime => _runtime;

  Timer? _timer;
  DateTime? _baselinedAt;
  int? _baselinePublished;
  int _deltaPublished = 0;
  String? _lastFinalized;
  CatalogLevel? _level;
  final _partialDays = <String>{};

  /// What the last tick did, for tests and logging.
  ({
    List<CatalogTransition> applied,
    CatalogSnapshot snapshot,
    bool reconciled,
    List<String> finalized,
  })?
  lastTick;

  DateTime? get baselinedAt => _baselinedAt;

  /// The rollup's clock, as UTC. The operator and publisher routes stamp it
  /// into the response as `asOf`, and the publisher clamp reads "today"
  /// from it so both agree on the day boundary.
  DateTime now() => _now().toUtc();

  void start() {
    if (_timer != null) return;
    unawaited(tick());
    _timer = Timer.periodic(interval, (_) => unawaited(tick()));
  }

  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
  }

  /// One pass: drain, snapshot, reconcile, finalize.
  Future<void> tick() async {
    final now = _now().toUtc();
    final today = analyticsDay(now);

    final snapshot = _directory.catalogSnapshot();
    _store.writeWorldSnapshot(
      snapshot.at,
      worlds: snapshot.activePublicWorlds,
      capacity: snapshot.worldCapacity,
    );
    _store.writeLevel(
      snapshot.at,
      published: snapshot.published,
      listed: snapshot.listed,
      publishers: snapshot.publishers,
    );
    _level = (
      published: snapshot.published,
      listed: snapshot.listed,
      publishers: snapshot.publishers,
      worlds: snapshot.activePublicWorlds,
      capacity: snapshot.worldCapacity,
    );

    var reconciled = true;
    final isBaselineTick = _baselinedAt == null;
    if (isBaselineTick) {
      // The baseline must exist before the drain, so that transitions for
      // games that predate measurement are not counted as new.
      _establishBaseline(snapshot, now);
    }

    // On the baseline tick the drain only advances the cursor and the
    // published delta: every game it sees is already in the baseline.
    final applied = _drain(seedingBaseline: isBaselineTick);
    if (!isBaselineTick) {
      reconciled = _reconcile(snapshot, today);
    }

    // Record today's levels and event counts now so the current day always
    // has a value; finalization only settles coverage.
    _writeLevels(today, AnalyticsCoverage.partial);
    _writeEventCounts(today, AnalyticsCoverage.partial);

    final finalized = _finalizeClosedDays(today);

    // Play summaries are derived from stored events, not from the drain,
    // so they run after it on the same tick and share the day boundary.
    _play.tick(today);

    // Runtime summaries run on the same tick and share the day boundary.
    _runtime.tick(today, at: now);

    _store.pruneWorldSnapshots();
    if (now.hour == 0 && now.minute < 5) _store.pruneDaily();

    lastTick = (
      applied: applied,
      snapshot: snapshot,
      reconciled: reconciled,
      finalized: finalized,
    );
  }

  // ---- baseline -----------------------------------------------------------

  void _establishBaseline(CatalogSnapshot snapshot, DateTime now) {
    _baselinedAt = now;
    for (final uri in snapshot.eligibleUris) {
      _store.noteFirstSeen(
        key: uri,
        kind: FirstSeenKind.game,
        at: now,
        baseline: true,
      );
    }
    for (final did in snapshot.eligibleDids) {
      _store.noteFirstSeen(
        key: did,
        kind: FirstSeenKind.publisher,
        at: now,
        baseline: true,
      );
    }
    _baselinePublished = snapshot.published;
    _deltaPublished = 0;
    _store.setMeta(_baselineKey, now.toIso8601String());
    _store.setMeta(_baselinePublishedKey, snapshot.published.toString());
    _store.setMeta(_deltaKey, '0');
    // Only the part of this day after the baseline was observed.
    _partialDays.add(analyticsDay(now));
    _persistPartialDays();
    log?.call(
      'analytics: baseline ${snapshot.published} games, '
      '${snapshot.publishers} publishers',
    );
  }

  // ---- drain --------------------------------------------------------------

  List<CatalogTransition> _drain({required bool seedingBaseline}) {
    final applied = <CatalogTransition>[];
    var cursor = _store.cursor;
    while (true) {
      final batch = _directory.outbox.readAfter(cursor, limit: 500);
      if (batch.isEmpty) break;
      for (final t in batch) {
        _apply(t, seedingBaseline: seedingBaseline);
      }
      final next = batch.last.seq;
      if (!_store.advanceCursor(cursor, next)) {
        log?.call('analytics: cursor moved during drain; stopping');
        break;
      }
      _directory.outbox.pruneThrough(next);
      cursor = next;
      applied.addAll(batch);
    }
    if (applied.isNotEmpty) {
      _store.setMeta(_deltaKey, _deltaPublished.toString());
    }
    return applied;
  }

  void _apply(CatalogTransition t, {required bool seedingBaseline}) {
    final day = analyticsDay(t.observedAt);
    switch (t.kind) {
      case CatalogOutbox.publish:
        // While seeding, the URI is already in the baseline's first-seen
        // set, so `noteFirstSeen` returns false and nothing is "new".
        if (!seedingBaseline &&
            _store.noteFirstSeen(
              key: t.uri,
              kind: FirstSeenKind.game,
              at: t.observedAt,
            )) {
          _bump(day, AnalyticsMetric.newGames);
        }
        if (!seedingBaseline &&
            _store.noteFirstSeen(
              key: t.did,
              kind: FirstSeenKind.publisher,
              at: t.observedAt,
            )) {
          _bump(day, AnalyticsMetric.newPublishers);
        }
        // Games that were published before the baseline are already in the
        // snapshot count; their transitions must not be added on top.
        if (!seedingBaseline) _deltaPublished += 1;
        break;
      case CatalogOutbox.unpublish:
        if (!seedingBaseline) {
          _deltaPublished -= 1;
          _bump(day, AnalyticsMetric.unpublished);
        }
        break;
      case CatalogOutbox.block:
        if (!seedingBaseline) {
          _deltaPublished -= 1;
          _bump(day, AnalyticsMetric.blockedGames);
        }
        break;
      case CatalogOutbox.updateBuild:
        if (!seedingBaseline) _bump(day, AnalyticsMetric.releases);
        break;
      case CatalogOutbox.updateOther:
        break;
    }
  }

  /// Event counts accumulate in `analytics_meta` while the day is open and
  /// are written as daily rows when the day closes.
  void _bump(String day, AnalyticsMetric metric) {
    final key = '$_countPrefix${metric.wireValue}:$day';
    final current = int.tryParse(_store.meta(key) ?? '') ?? 0;
    _store.setMeta(key, (current + 1).toString());
  }

  int _count(String day, AnalyticsMetric metric) =>
      int.tryParse(
        _store.meta('$_countPrefix${metric.wireValue}:$day') ?? '',
      ) ??
      0;

  // ---- reconcile ----------------------------------------------------------

  /// True when the derived and observed published counts agree.
  bool _reconcile(CatalogSnapshot snapshot, String today) {
    final derived = (_baselinePublished ?? 0) + _deltaPublished;
    if (derived == snapshot.published) return true;
    log?.call(
      'analytics: drift on $today: derived $derived, '
      'observed ${snapshot.published}; resetting to observed',
    );
    _baselinePublished = snapshot.published;
    _deltaPublished = 0;
    _store.setMeta(_baselinePublishedKey, snapshot.published.toString());
    _store.setMeta(_deltaKey, '0');
    _partialDays.add(today);
    _persistPartialDays();
    return false;
  }

  // ---- levels -------------------------------------------------------------

  void _writeLevels(String day, AnalyticsCoverage coverage) {
    final level = _level;
    if (level == null) return;
    final c = _partialDays.contains(day) ? AnalyticsCoverage.partial : coverage;
    _store.writeDaily(day, AnalyticsMetric.publishedGames, level.published, c);
    _store.writeDaily(day, AnalyticsMetric.listedGames, level.listed, c);
    _store.writeDaily(day, AnalyticsMetric.publishers, level.publishers, c);
    _store.writeDaily(day, AnalyticsMetric.activePublicWorlds, level.worlds, c);
  }

  /// Event counts, as daily rows with [coverage].
  void _writeEventCounts(String day, AnalyticsCoverage coverage) {
    for (final metric in [
      AnalyticsMetric.newGames,
      AnalyticsMetric.newPublishers,
      AnalyticsMetric.releases,
      AnalyticsMetric.unpublished,
      AnalyticsMetric.blockedGames,
    ]) {
      _store.writeDaily(day, metric, _count(day, metric), coverage);
    }
  }

  // ---- day boundaries -----------------------------------------------------

  /// Finalizes every day that has closed since the last pass, and returns
  /// them. A day with no observation at all (before the baseline) gets no
  /// rows, so it reads as `unavailable` rather than zero.
  List<String> _finalizeClosedDays(String today) {
    if (_baselinedAt == null) return const [];
    final closed = <String>[];
    var day = _lastFinalized == null
        ? analyticsDay(_baselinedAt!)
        : nextAnalyticsDay(_lastFinalized!);
    var guard = 0;
    while (day.compareTo(today) < 0 && guard < 100_000) {
      _finalize(day);
      closed.add(day);
      _lastFinalized = day;
      day = nextAnalyticsDay(day);
      guard++;
    }
    if (closed.isNotEmpty) _store.setMeta(_lastFinalizedKey, _lastFinalized!);
    return closed;
  }

  void _finalize(String day) {
    // Event counts are exact whenever the day was observed at all.
    final observed =
        _store.daily(day, AnalyticsMetric.publishedGames) != null ||
        _count(day, AnalyticsMetric.newGames) > 0 ||
        _count(day, AnalyticsMetric.releases) > 0 ||
        _count(day, AnalyticsMetric.unpublished) > 0 ||
        _count(day, AnalyticsMetric.blockedGames) > 0;
    if (!observed) {
      // Never observed: no rows. The API renders the gap.
      return;
    }
    final coverage = _partialDays.contains(day)
        ? AnalyticsCoverage.partial
        : AnalyticsCoverage.complete;

    // Levels: the close is the last level recorded before the boundary,
    // looked up from the per-tick level table rather than assumed.
    final level = _store.levelAtEndOf(day);
    final worlds = _store.worldSnapshotAtEndOf(day);
    if (level != null) {
      _store.finalizeDaily(
        day,
        AnalyticsMetric.publishedGames,
        level.published,
        coverage,
      );
      _store.finalizeDaily(
        day,
        AnalyticsMetric.listedGames,
        level.listed,
        coverage,
      );
      _store.finalizeDaily(
        day,
        AnalyticsMetric.publishers,
        level.publishers,
        coverage,
      );
    }
    if (worlds != null) {
      _store.finalizeDaily(
        day,
        AnalyticsMetric.activePublicWorlds,
        worlds.worlds,
        coverage,
      );
    }
    for (final metric in [
      AnalyticsMetric.newGames,
      AnalyticsMetric.newPublishers,
      AnalyticsMetric.releases,
      AnalyticsMetric.unpublished,
      AnalyticsMetric.blockedGames,
    ]) {
      _store.finalizeDaily(day, metric, _count(day, metric), coverage);
    }
  }

  // ---- persistence of in-memory state ---------------------------------------

  void _persistPartialDays() {
    _store.setMeta(_partialKey, _partialDays.join(','));
  }

  Set<String> _readPartialDays() {
    final raw = _store.meta(_partialKey) ?? '';
    return raw.isEmpty ? <String>{} : raw.split(',').toSet();
  }

  // ---- reads --------------------------------------------------------------

  /// The series the API serves. Days with no row are `unavailable`, never
  /// zero. [to] is exclusive. Per-game metrics come from the play rollup.
  AnalyticsSeries series(
    AnalyticsMetric metric,
    AnalyticsDay from,
    AnalyticsDay to, {
    String? game,
  }) {
    if (metric.isPerGame) {
      return _play.series(metric, game!, from, to);
    }
    if (metric.isRuntime) {
      return _runtime.series(metric, from, to);
    }
    final points = <AnalyticsPoint>[];
    for (final day in analyticsDays(from, to)) {
      final row = _store.daily(day, metric);
      points.add((
        start: parseAnalyticsDay(day)!,
        value: row?.value,
        coverage: row?.coverage ?? AnalyticsCoverage.unavailable,
      ));
    }
    return (
      metric: metric,
      unit: metric.unit,
      source: 'directory',
      asOf: _now().toUtc(),
      game: null,
      points: points,
    );
  }

  /// The current snapshot-derived level for a metric, for the API's live
  /// view; null before the baseline.
  int? current(AnalyticsMetric metric) {
    final level = _level;
    if (level == null) return null;
    return switch (metric) {
      AnalyticsMetric.publishedGames => level.published,
      AnalyticsMetric.listedGames => level.listed,
      AnalyticsMetric.publishers => level.publishers,
      AnalyticsMetric.activePublicWorlds => level.worlds,
      _ => null,
    };
  }
}
