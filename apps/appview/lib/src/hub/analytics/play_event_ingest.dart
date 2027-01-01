/// Accepts a batch of browser play events from the gateway.
///
/// The gateway has already checked the caller is a worker; this is the
/// trust boundary for the *content*. [accept] decodes with
/// [decodePlayBatch] (shape, bounds, allowlists), then checks every event
/// against the catalog: the game must be an eligible listing whose current
/// build reference has the reported CID. A report for a build the catalog
/// no longer names is stale and dropped, since the metric is "published
/// catalog launches".
///
/// Invalid input is dropped, never refused loudly: a player's browser must
/// not see, retry on, or be delayed by a collector problem. [accept]
/// returns what happened for the gateway's own metrics and the log.
library;

import 'analytics.dart';

typedef PlayIngestResult = ({int accepted, int rejected});

final class PlayEventIngest {
  PlayEventIngest({
    required AnalyticsStore store,
    required bool Function(String game, String cid) isPublishedBuild,
    DateTime Function()? now,
    this.log,
    // The public parameters are `store:` and `isPublishedBuild:`; the
    // fields are private, so an initializing formal would have to expose
    // them. Named parameters cannot be private.
    // ignore: prefer_initializing_formals
  }) : _store = store,
       // ignore: prefer_initializing_formals
       _isPublishedBuild = isPublishedBuild,
       _now = now ?? DateTime.now;

  final AnalyticsStore _store;
  final bool Function(String game, String cid) _isPublishedBuild;
  final DateTime Function() _now;
  final void Function(String message)? log;

  /// Accepts a raw JSON body. Always returns; never throws on bad input.
  PlayIngestResult accept(String body) {
    final batch = decodePlayBatch(body, receivedAt: _now());
    if (batch == null) {
      log?.call('analytics: play batch rejected (shape)');
      return (accepted: 0, rejected: 1);
    }
    // Stale-build events are filtered, not fatal: one game being updated
    // mid-session must not drop the other games' reports in the batch.
    final events = [
      for (final e in batch.events)
        if (_isPublishedBuild(e.game, e.cid)) e,
    ];
    final rejected = batch.events.length - events.length;
    if (rejected > 0) {
      log?.call('analytics: $rejected play events dropped (unpublished build)');
    }
    if (events.isEmpty) return (accepted: 0, rejected: rejected);
    final stored = _store.storePlayBatch((
      events: events,
      receivedAt: batch.receivedAt,
    ));
    return (accepted: stored, rejected: rejected + (events.length - stored));
  }
}
