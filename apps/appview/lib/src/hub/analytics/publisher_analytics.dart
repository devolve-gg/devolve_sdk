/// The publisher view of analytics: one signed-in publisher's own games,
/// completed UTC days only, small audiences withheld.
///
/// The rules are pure functions here so they can be tested without a
/// listener. [publisherAnalytics] is what the route handler calls; the
/// handler does auth, throttling and JSON and nothing else.
///
/// This release is **browser metrics only**. Catalog metrics describe the
/// whole installation, and runtime metrics are installation-wide (a World
/// key is opaque to the AppView and is not attributed to a game), so neither
/// can be scoped to one publisher. Bounded by [isPublisherMetric].
library;

import '../directory.dart' show catalogUriPattern;
import 'analytics.dart';

/// The smallest audience a publisher may see: a day on which fewer than
/// this many launches were reported is withheld.
///
/// The threshold is on **launches**, not on the metric being asked for, so
/// a day's other figures cannot reveal what the hidden one held: a reported
/// `failed_launches` against a hidden `launches` would leak the launch
/// count by subtraction.
const publisherMinLaunches = 5;

/// What the publisher route answers: a series, or the status and error code
/// to send instead.
typedef PublisherAnalytics = ({
  int status,
  AnalyticsSeries? series,
  String? code,
  String? message,
});

/// The metrics a publisher may read: the browser play metrics, and the
/// world-level runtime metrics attributed to their game. The account-based
/// runtime metrics are installation-wide only.
bool isPublisherMetric(AnalyticsMetric metric) =>
    metric.isPerGame || metric.isRuntimePerGame;

/// The publisher's series for one of their own games.
///
/// [today] is the rollup's current UTC day. The range is clamped to
/// completed days — today is still open, so `to` (exclusive) never passes
/// today, and a range with no completed day answers with no points rather
/// than a partial one.
PublisherAnalytics publisherAnalytics({
  required CatalogRollup rollup,
  required String publisherDid,
  required Map<String, String> params,
  required AnalyticsDay today,
}) {
  final base = parseAnalyticsQuery(params, runtimeGame: true);
  if (base.error != null) {
    return (
      status: 400,
      series: null,
      code: 'invalid_request',
      message: base.error,
    );
  }
  final metric = base.metric!;
  if (!isPublisherMetric(metric)) {
    return (
      status: 400,
      series: null,
      code: 'invalid_request',
      message:
          'metric must be one of: '
          '${AnalyticsMetric.values.where(isPublisherMetric).map((m) => m.wireValue).join(', ')}',
    );
  }
  final game = base.game!;
  final parsed = _catalogUri(game);
  // The publisher DID comes from the session, never from the request, so a
  // game URI outside the caller's own catalog is refused identically whether
  // or not it exists: no answer reveals another publisher's game.
  if (parsed == null || parsed.publisherDid != publisherDid) {
    return (
      status: 403,
      series: null,
      code: 'forbidden',
      message: 'you can only read analytics for your own games',
    );
  }
  final from = base.from!;
  final to = base.to!;
  final capped = to.compareTo(today) > 0 ? today : to;
  final asOf = rollup.now();
  final source = metric.isRuntimePerGame ? 'runtime' : 'browser';
  final AnalyticsSeries series = from.compareTo(capped) >= 0
      ? (
          metric: metric,
          unit: metric.unit,
          source: source,
          asOf: asOf,
          game: game,
          points: const <AnalyticsPoint>[],
        )
      : metric.isRuntimePerGame
      ? rollup.runtime.gameSeries(metric, game, from, capped)
      : rollup.series(metric, from, capped, game: game);
  return (
    status: 200,
    series: suppressSmallAudience(
      series,
      // The audience threshold is on launches for the browser metrics. A
      // runtime day has no launch count: its audience is the day's peak
      // simultaneous slots, the closest per-game signal available until
      // per-game account keys exist (step 2). A peak of zero is a real zero,
      // and such a day is withheld like any other small audience.
      audienceOn: (start) => metric.isRuntimePerGame
          ? rollup.runtime.gameAudience(analyticsDay(start), game)
          : rollup.play.launchesOn(analyticsDay(start), game),
    ),
    code: null,
    message: null,
  );
}

/// Withholds every day whose audience is below [min].
///
/// A day with no summary at all ([audienceOn] returns null) is left exactly
/// as the rollup produced it: it is `unavailable` because nothing was
/// observed, and marking it `suppressed` would claim something was hidden
/// when nothing was. A day with an audience but too small becomes
/// `suppressed` with a null value — for every metric on that day, so the
/// visible ones cannot be subtracted from the hidden ones.
///
/// Suppression is applied before anything is summed or exported: the
/// publisher route serves only per-day points, so there is no total that
/// could reveal a withheld day by subtraction. Anything that later adds a
/// total must sum this output, not the unsuppressed series.
AnalyticsSeries suppressSmallAudience(
  AnalyticsSeries series, {
  required int? Function(DateTime start) audienceOn,
  int min = publisherMinLaunches,
}) {
  final points = <AnalyticsPoint>[];
  for (final point in series.points) {
    final audience = audienceOn(point.start);
    if (audience == null || audience >= min) {
      points.add(point);
      continue;
    }
    points.add((
      start: point.start,
      value: null,
      coverage: AnalyticsCoverage.suppressed,
    ));
  }
  return (
    metric: series.metric,
    unit: series.unit,
    source: series.source,
    asOf: series.asOf,
    game: series.game,
    points: points,
  );
}

({String publisherDid, String rkey})? _catalogUri(String raw) {
  if (!catalogUriPattern.hasMatch(raw)) return null;
  final parts = raw.substring('at://'.length).split('/');
  if (parts.length != 3) return null;
  return (publisherDid: parts[0], rkey: parts[2]);
}
