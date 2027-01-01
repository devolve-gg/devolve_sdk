import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:devolve_realtime/devolve_realtime.dart'
    show
        RuntimeSampler,
        nextRuntimeSampleBoundary,
        runtimeDay,
        runtimeSampleVersion;

/// In-memory moderation and `did:web` approval mirror synced from `apps/appview`
/// (`GET /internal/worker/moderation?since=<rev>`).
///
/// Replaces local SQLite moderation storage so every `multiplayer_runtime` replica
/// stays stateless and evicts newly blocked worlds across the fleet within
/// [pollInterval].
class ModerationSync {
  ModerationSync({
    String? nodeOrigin,
    String? internalToken,
    this.pollInterval = const Duration(seconds: 5),
    this.onDidBlocked,
    this.onGameBlocked,
    this.onRealtimeRevoked,
    HttpClient? client,
  }) : _nodeOrigin = nodeOrigin?.trim(),
       _internalToken = internalToken?.trim(),
       _client = client ?? HttpClient(),
       _ownsClient = client == null;

  final String? _nodeOrigin;
  final String? _internalToken;
  final Duration pollInterval;
  final Future<void> Function(String did)? onDidBlocked;
  final Future<void> Function(String gameUri)? onGameBlocked;
  final Future<void> Function(String gameUri)? onRealtimeRevoked;
  final HttpClient _client;
  final bool _ownsClient;

  static const int _maxResponseBytes = 512 * 1024;

  final _blockedDids = <String>{};
  final _blockedGames = <String>{};
  final _approvedDidWeb = <String>{};
  final _realtimeEnabledGames = <String>{};

  int? _revision;
  Timer? _timer, _sampleTimer;
  RuntimeSampler? _runtimeSampler;
  final _samples = <String>[];
  bool _reporting = false;

  void reportRuntime(RuntimeSampler sampler) {
    if (!isConfigured) return;
    _runtimeSampler = sampler..attach();
  }

  bool _syncing = false;
  bool _closed = false;

  bool isDidBlocked(String did) => _blockedDids.contains(did);
  bool isGameBlocked(String gameUri) => _blockedGames.contains(gameUri);
  bool isDidWebApproved(String did) => _approvedDidWeb.contains(did);
  bool isRealtimeEnabled(String gameUri) =>
      _realtimeEnabledGames.contains(gameUri);
  int? get revision => _revision;

  bool get isConfigured =>
      (_nodeOrigin?.isNotEmpty ?? false) &&
      (_internalToken?.isNotEmpty ?? false);

  /// Starts periodic background polling (and fires an immediate sync).
  void start() {
    if (!isConfigured || _closed || _timer != null) return;
    unawaited(syncNow());
    _timer = Timer.periodic(pollInterval, (_) => unawaited(syncNow()));
    _scheduleSample();
  }

  /// Performs a single poll against `/internal/worker/moderation`.
  Future<void> syncNow() async {
    if (!isConfigured || _closed || _syncing) return;
    _syncing = true;
    try {
      final day = runtimeDay(DateTime.now());
      final base = Uri.parse(_nodeOrigin!);
      final uri = base
          .resolve('/internal/worker/moderation')
          .replace(
            queryParameters: {
              if (_revision != null) 'since': '$_revision',
              if (_runtimeSampler case final sampler?)
                'analyticsDay': sampler.hasKeyFor(day) ? day : 'missing',
            },
          );
      final request = await _client
          .getUrl(uri)
          .timeout(const Duration(seconds: 5));
      request.followRedirects = false;
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer $_internalToken',
      );
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      if (response.statusCode == HttpStatus.notModified) {
        await response.drain<void>();
        return;
      }
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        return;
      }
      final bytes = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 5))) {
        if (bytes.length + chunk.length > _maxResponseBytes) return;
        bytes.addAll(chunk);
      }
      final parsed = jsonDecode(utf8.decode(bytes));
      if (parsed is! Map<String, dynamic> || parsed['revision'] is! int) return;
      for (final key in ['blockedDids', 'blockedGames', 'approvedDidWeb']) {
        final values = parsed[key];
        if (values is! List || values.any((v) => v is! String || v.isEmpty))
          return;
      }
      final rawGrants = parsed['realtimeEnabledGames'];
      if (rawGrants != null &&
          (rawGrants is! List ||
              rawGrants.any((v) => v is! String || v.isEmpty))) {
        return;
      }

      final keys = parsed['analyticsDayKeys'];
      if (keys is Map) {
        _runtimeSampler?.setDayKeys({
          for (final entry in keys.entries)
            if (entry.key is String && entry.value is String)
              entry.key as String: entry.value as String,
        });
      }

      final nextDids = _stringSet(parsed['blockedDids']);
      final nextGames = _stringSet(parsed['blockedGames']);
      final nextDidWeb = _stringSet(parsed['approvedDidWeb']);
      final nextRealtimeEnabled = rawGrants == null
          ? _realtimeEnabledGames.toSet()
          : _stringSet(rawGrants);

      final addedDids = nextDids.difference(_blockedDids);
      final addedGames = nextGames.difference(_blockedGames);
      final revokedRealtime = rawGrants == null
          ? const <String>{}
          : _realtimeEnabledGames.difference(nextRealtimeEnabled);

      _blockedDids
        ..clear()
        ..addAll(nextDids);
      _blockedGames
        ..clear()
        ..addAll(nextGames);
      _approvedDidWeb
        ..clear()
        ..addAll(nextDidWeb);
      if (rawGrants != null) {
        _realtimeEnabledGames
          ..clear()
          ..addAll(nextRealtimeEnabled);
      }
      if (parsed['revision'] is int) {
        _revision = parsed['revision'] as int;
      }

      for (final did in addedDids) {
        await onDidBlocked?.call(did);
      }
      for (final game in addedGames) {
        await onGameBlocked?.call(game);
      }
      for (final game in revokedRealtime) {
        await onRealtimeRevoked?.call(game);
      }
    } catch (_) {
      // Transient appview errors leave the last known moderation sets intact.
    } finally {
      _syncing = false;
    }
  }

  void _scheduleSample() {
    if (_closed || _runtimeSampler == null) return;
    final now = DateTime.now().toUtc();
    final boundary = nextRuntimeSampleBoundary(
      now.add(const Duration(milliseconds: 1)),
    );
    _sampleTimer = Timer(boundary.difference(now), () {
      _scheduleSample();
      unawaited(_reportRuntime(boundary));
    });
  }

  Future<void> _reportRuntime(DateTime boundary) async {
    if (_closed || _reporting) return;
    _reporting = true;
    try {
      for (final sample in _runtimeSampler!.takeSnapshots(boundary)) {
        _samples.add(_runtimeBody(sample));
      }
      if (_samples.length > 8) _samples.removeRange(0, _samples.length - 8);
      final uri = Uri.parse(
        _nodeOrigin!,
      ).resolve('/internal/worker/runtime-samples');
      while (_samples.isNotEmpty && !_closed) {
        final request = await _client
            .postUrl(uri)
            .timeout(const Duration(seconds: 5));
        request
          ..followRedirects = false
          ..headers.set(
            HttpHeaders.authorizationHeader,
            'Bearer $_internalToken',
          )
          ..headers.contentType = ContentType.json
          ..write(_samples.first);
        final response = await request.close().timeout(
          const Duration(seconds: 5),
        );
        await response.drain<void>().timeout(const Duration(seconds: 5));
        if (response.statusCode >= 500 || response.statusCode == 429) return;
        _samples.removeAt(0);
      }
    } catch (_) {
      // Keep the unsent samples for the next reporting boundary.
    } finally {
      _reporting = false;
    }
  }

  String _runtimeBody(Map<String, Object?> sample) {
    String encode() => jsonEncode({
      'v': runtimeSampleVersion,
      'samples': [sample],
    });
    var body = encode();
    for (final key in ['seen', 'used', 'accounts', 'worlds']) {
      while (utf8.encode(body).length > 256 * 1024) {
        final entries = sample[key] as List;
        if (entries.isEmpty) break;
        sample[key] = entries.sublist(0, entries.length ~/ 2);
        // `usedGames` is keyed by the used World keys, so a truncated `used`
        // must drop the attributions it no longer names: the collector
        // refuses a batch whose `usedGames` points at a World `used` omits.
        if (key == 'used' && sample['usedGames'] is Map) {
          final kept = (sample['used'] as List).toSet();
          sample['usedGames'] = {
            for (final entry in (sample['usedGames'] as Map).entries)
              if (kept.contains(entry.key)) entry.key: entry.value,
          };
        }
        // `accountGames` names keys from `accounts` (connected) and `seen`,
        // so a truncated list drops the keys it no longer carries: the
        // collector refuses a batch whose accountGames names a key the flat
        // lists omit.
        if ((key == 'accounts' || key == 'seen') &&
            sample['accountGames'] is Map) {
          final kept = (sample[key] as List).toSet();
          final field = key == 'accounts' ? 'connected' : 'seen';
          final games = <String, Object?>{};
          for (final entry in (sample['accountGames'] as Map).entries) {
            final raw = entry.value;
            if (raw is! Map) continue;
            final trimmed = [
              for (final k in (raw[field] as List? ?? const []))
                if (kept.contains(k)) k,
            ];
            final other = key == 'accounts' ? 'seen' : 'connected';
            final otherList = raw[other] as List? ?? const [];
            if (trimmed.isEmpty && otherList.isEmpty) continue;
            games[entry.key as String] = {
              ...raw.cast<String, Object?>(),
              field: trimmed,
            };
          }
          if (games.isEmpty) {
            sample.remove('accountGames');
          } else {
            sample['accountGames'] = games;
          }
        }
        sample['truncated'] = true;
        body = encode();
      }
    }
    return body;
  }

  void close() {
    _closed = true;
    _timer?.cancel();
    _timer = null;
    _sampleTimer?.cancel();
    if (_ownsClient) _client.close(force: true);
  }

  static Set<String> _stringSet(Object? raw) => {
    if (raw is List)
      for (final item in raw)
        if (item is String && item.isNotEmpty) item,
  };
}
