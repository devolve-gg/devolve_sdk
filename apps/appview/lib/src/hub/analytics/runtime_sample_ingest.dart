/// Accepts a batch of runtime samples from an enrolled runtime.
///
/// The caller has already been authenticated as a worker by
/// [WorkerInternalApi]; [source] is that worker's node ID, so two runtimes
/// can never overwrite each other's live state. This class is the trust
/// boundary for the *content*: [accept] decodes with [decodeRuntimeBatch]
/// (shape, bounds, key and boot formats, monotonic sequences) and applies
/// the batch atomically in [AnalyticsStore.applyRuntimeBatch].
///
/// Unlike browser play events, a malformed batch is refused with 400: the
/// caller is a trusted operator-enrolled runtime, so a shape error is a
/// deployment bug worth seeing, not something a player's browser must be
/// spared.
library;

import 'dart:convert';
import 'dart:math';

import 'analytics.dart';

typedef RuntimeIngestResult = ({
  bool ok,
  int applied,
  int duplicates,
  int rejected,
  String? error,
});

final class RuntimeSampleIngest {
  RuntimeSampleIngest({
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

  /// Accepts a raw JSON body from [source]. Never throws on bad input.
  RuntimeIngestResult accept(String source, String body) {
    final batch = decodeRuntimeBatch(body);
    if (batch == null) {
      log?.call('analytics: runtime batch rejected (shape) from $source');
      return (
        ok: false,
        applied: 0,
        duplicates: 0,
        rejected: 0,
        error: 'invalid runtime sample batch',
      );
    }
    final before = _store.runtimeMissedSequences(source);
    final result = _store.applyRuntimeBatch(
      source,
      batch.samples,
      receivedAt: _now(),
    );
    final missed = _store.runtimeMissedSequences(source) - before;
    if (missed > 0) {
      log?.call('analytics: runtime $source missed $missed sample(s)');
    }
    if (result.applied > 0 || result.duplicates > 0 || result.rejected > 0) {
      log?.call(
        'analytics: runtime batch from $source: ${result.applied} applied, '
        '${result.duplicates} duplicate, ${result.rejected} rejected',
      );
    }
    return (
      ok: true,
      applied: result.applied,
      duplicates: result.duplicates,
      rejected: result.rejected,
      error: null,
    );
  }

  /// The day secrets to hand to enrolled runtimes: [day] and the day before
  /// it, issuing a fresh random secret for [day] if none exists yet. The
  /// same call serves the moderation snapshot response, so a runtime learns
  /// the new day's secret on its next poll without an extra round trip.
  Map<String, String> dayKeysFor(String day) {
    _store.ensureRuntimeDayKey(day, _newSecret);
    return _store.runtimeDayKeys(day);
  }

  /// Today's UTC day, by this collector's clock.
  String get today => analyticsDay(_now().toUtc());

  /// 32 random bytes, base64. The secret is stored by the AppView and
  /// issued to every enrolled runtime; a runtime keeps it only in memory
  /// for the correction window.
  static String _newSecret() {
    final bytes = _randomBytes(32);
    return base64Encode(bytes);
  }

  static List<int> _randomBytes(int length) {
    // Random.secure() is the platform CSPRNG.
    final rng = Random.secure();
    return [for (var i = 0; i < length; i++) rng.nextInt(256)];
  }
}
