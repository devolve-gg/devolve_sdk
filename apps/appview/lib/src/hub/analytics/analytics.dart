/// Operator analytics: the catalog the directory indexes, and browser
/// play reports from the game shell.
///
/// Catalog metrics cover what the directory accepts (published games,
/// publishers, open public Worlds) and how it changed (new games,
/// releases, unpublishes, blocks). Play metrics cover what the shell
/// observed: launches, loaded frames, ten-second plays, failures and
/// load times. Neither involves player-identifying data: catalog records
/// are public, and a play event carries a random launch ID and nothing
/// about who is behind it.
///
/// Counts are never inferred for days before measurement began. A point
/// with [AnalyticsCoverage.unavailable] means exactly that.
library;

import '../directory.dart' show catalogUriPattern;

export 'analytics_store.dart';
export 'catalog_outbox.dart';
export 'catalog_rollup.dart';
export 'catalog_snapshot.dart';
export 'play_event.dart';
export 'play_event_ingest.dart';
export 'play_rollup.dart';
export 'publisher_analytics.dart';
export 'runtime_rollup.dart';
export 'runtime_sample.dart';
export 'runtime_sample_ingest.dart';

/// A stable wire value, in the style of the `devolve_worlds` enums.
abstract interface class AnalyticsValue implements Enum {
  String get wireValue;
}

/// What a series counts. Wire values are the operator API's contract.
enum AnalyticsMetric implements AnalyticsValue {
  publishedGames('published_games', 'count'),
  listedGames('listed_games', 'count'),
  publishers('publishers', 'count'),
  newGames('new_games', 'count'),
  newPublishers('new_publishers', 'count'),
  releases('releases', 'count'),
  unpublished('unpublished', 'count'),
  blockedGames('blocked_games', 'count'),
  activePublicWorlds('active_public_worlds', 'count'),

  // Browser play reports, per game. These describe reports received:
  // a browser that never reported is invisible, so they are estimates.
  launches('launches', 'count'),
  loadedFrames('loaded_frames', 'count'),
  plays('plays', 'count'),
  failedLaunches('failed_launches', 'count'),
  unresolvedLaunches('unresolved_launches', 'count'),
  playLoadP95('play_load_p95', 'milliseconds'),

  // Runtime reports from enrolled runtimes, installation-wide. Account and
  // World keys are 16-byte HMACs under the installation's daily secret;
  // the AppView never sees a DID or a World address for these.
  connectedAccounts('connected_accounts', 'count'),
  activeAccounts('active_accounts', 'count'),
  occupiedWorlds('occupied_worlds', 'count'),
  worldsUsed('worlds_used', 'count'),
  connectedSlots('connected_slots', 'count'),
  peakSlots('peak_slots', 'count');

  const AnalyticsMetric(this.wireValue, this.unit);

  @override
  final String wireValue;

  /// The unit the API reports for the series.
  final String unit;

  /// Whether the metric is a running total of the catalog (a level, last
  /// value of the day) or a count of events during the day (a flow).
  bool get isLevel =>
      this == publishedGames ||
      this == listedGames ||
      this == publishers ||
      this == activePublicWorlds;

  /// Whether the metric is counted per game and so requires a `game`
  /// scope in the query. The data is stored per game; an installation-
  /// wide figure is a sum across games, which the client can do from the
  /// per-game series when it wants one.
  bool get isPerGame => index >= launches.index && index <= playLoadP95.index;

  /// Whether the metric comes from the runtime source. Runtime metrics are
  /// installation-wide in the operator query: a World key is opaque and not
  /// attributed to a game there. The publisher view can ask for the
  /// world-level ones per game (see [isRuntimePerGame]).
  bool get isRuntime => index >= connectedAccounts.index;

  /// Whether the metric is attributed per game for the publisher view: the
  /// world-level runtime metrics and the two account metrics, which the
  /// sample attributes per game through `accountGames`.
  bool get isRuntimePerGame =>
      this == occupiedWorlds ||
      this == worldsUsed ||
      this == connectedSlots ||
      this == peakSlots ||
      this == connectedAccounts ||
      this == activeAccounts;

  /// Whether the metric describes the current moment on the runtime source
  /// rather than a total for the day: connected accounts, occupied Worlds
  /// and open slots. For a closed day the series reports the closing level.
  bool get isLive =>
      this == connectedAccounts ||
      this == occupiedWorlds ||
      this == connectedSlots;

  /// The value of a live metric from a recorded runtime level.
  int? liveValue(({int accounts, int worlds, int slots}) level) =>
      switch (this) {
        AnalyticsMetric.connectedAccounts => level.accounts,
        AnalyticsMetric.occupiedWorlds => level.worlds,
        AnalyticsMetric.connectedSlots => level.slots,
        _ => null,
      };

  static AnalyticsMetric? tryParse(String value) {
    for (final metric in values) {
      if (metric.wireValue == value) return metric;
    }
    return null;
  }
}

/// How much to trust a point.
enum AnalyticsCoverage implements AnalyticsValue {
  /// The directory was observed for the whole bucket and reconciled.
  complete('complete'),

  /// Some of the bucket was observed, or the history and the catalog
  /// disagreed. The value is the best observation, not a full count.
  partial('partial'),

  /// No observation. The value is null; it is not zero.
  unavailable('unavailable'),

  /// Withheld by policy. Reserved for the publisher view; the operator
  /// API never emits it.
  suppressed('suppressed');

  const AnalyticsCoverage(this.wireValue);

  @override
  final String wireValue;
}

/// One day of one metric.
typedef AnalyticsPoint = ({
  DateTime start,
  int? value,
  AnalyticsCoverage coverage,
});

/// A series as the API returns it. [game] is set for per-game metrics.
typedef AnalyticsSeries = ({
  AnalyticsMetric metric,
  String unit,
  String source,
  DateTime asOf,
  String? game,
  List<AnalyticsPoint> points,
});

/// A UTC calendar day, as stored (`YYYY-MM-DD`).
typedef AnalyticsDay = String;

/// Formats [day] as a stored calendar day.
AnalyticsDay analyticsDay(DateTime time) {
  final utc = time.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${utc.year.toString().padLeft(4, '0')}-${two(utc.month)}-${two(utc.day)}';
}

/// Parses a stored calendar day; null when malformed or not a real date.
DateTime? parseAnalyticsDay(String day) {
  final match = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(day);
  if (match == null) return null;
  final year = int.parse(match[1]!);
  final month = int.parse(match[2]!);
  final date = int.parse(match[3]!);
  if (month < 1 || month > 12 || date < 1 || date > 31) return null;
  final parsed = DateTime.utc(year, month, date);
  // Rejects Feb 30 and the like: DateTime would roll them into March.
  if (parsed.year != year || parsed.month != month || parsed.day != date) {
    return null;
  }
  return parsed;
}

/// The day after [day], as a stored calendar day.
AnalyticsDay nextAnalyticsDay(AnalyticsDay day) =>
    analyticsDay(parseAnalyticsDay(day)!.add(const Duration(days: 1)));

/// Enumerates [from] (inclusive) to [to] (exclusive), as stored days.
Iterable<AnalyticsDay> analyticsDays(AnalyticsDay from, AnalyticsDay to) sync* {
  var day = from;
  var guard = 0;
  while (day != to && guard < 100_000) {
    yield day;
    day = nextAnalyticsDay(day);
    guard++;
  }
}

/// The longest range the operator API serves, in days.
const analyticsMaxRange = 400;

/// A parsed `GET /operator/analytics` query. Exactly one of [error] or the
/// metric/from/to triple is set. [game] is the catalog URI a per-game
/// metric is scoped to, and null for installation-wide metrics.
typedef AnalyticsQuery = ({
  AnalyticsMetric? metric,
  AnalyticsDay? from,
  AnalyticsDay? to,
  String? game,
  String? error,
});

/// Validates an analytics query string. Pure, so the rules are testable
/// without a listener. [runtimeGame] admits `game=` on the world-level
/// runtime metrics, which only the publisher route does.
AnalyticsQuery parseAnalyticsQuery(
  Map<String, String> params, {
  bool runtimeGame = false,
}) {
  final metric = AnalyticsMetric.tryParse(params['metric'] ?? '');
  if (metric == null) {
    return (
      metric: null,
      from: null,
      to: null,
      game: null,
      error:
          'metric must be one of: '
          '${AnalyticsMetric.values.map((m) => m.wireValue).join(', ')}',
    );
  }
  final bucket = params['bucket'] ?? 'day';
  if (bucket != 'day') {
    return (
      metric: null,
      from: null,
      to: null,
      game: null,
      error: 'bucket must be day',
    );
  }
  final fromText = params['from'] ?? '';
  final toText = params['to'] ?? '';
  final from = parseAnalyticsDay(fromText);
  final to = parseAnalyticsDay(toText);
  if (from == null || to == null) {
    return (
      metric: null,
      from: null,
      to: null,
      game: null,
      error:
          'from and to must be UTC dates (YYYY-MM-DD); to is exclusive',
    );
  }
  if (!from.isBefore(to)) {
    return (
      metric: null,
      from: null,
      to: null,
      game: null,
      error: 'from must be before to',
    );
  }
  if (to.difference(from).inDays > analyticsMaxRange) {
    return (
      metric: null,
      from: null,
      to: null,
      game: null,
      error: 'range must be at most $analyticsMaxRange days',
    );
  }
  final game = params['game'];
  // The publisher view asks for the world-level runtime metrics per game
  // ([AnalyticsMetric.isRuntimePerGame]); the operator route keeps them
  // installation-wide (its query has no per-game runtime source), so the
  // allowance is opt-in.
  final perGame = metric.isPerGame || (runtimeGame && metric.isRuntimePerGame);
  if (perGame) {
    if (game == null || !catalogUriPattern.hasMatch(game)) {
      return (
        metric: null,
        from: null,
        to: null,
        game: null,
        error:
            'game must be a catalog record URI '
            '(at://did/gg.devolve.game.catalog/…)',
      );
    }
  } else if (game != null) {
    return (
      metric: null,
      from: null,
      to: null,
      game: null,
      error: 'game is not a valid scope for ${metric.wireValue}',
    );
  }
  return (metric: metric, from: fromText, to: toText, game: game, error: null);
}

/// A series as the operator API returns it.
Map<String, dynamic> analyticsSeriesJson(AnalyticsSeries series) => {
  'scope': series.game == null ? 'installation' : 'game',
  'game': ?series.game,
  'metric': series.metric.wireValue,
  'unit': series.unit,
  'source': series.source,
  'bucket': 'day',
  'asOf': series.asOf.toIso8601String(),
  'points': [
    for (final p in series.points)
      {
        'start': p.start.toIso8601String(),
        'value': p.value,
        'coverage': p.coverage.wireValue,
      },
  ],
};
