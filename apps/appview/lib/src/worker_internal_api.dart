import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_publishing/devolve_publishing.dart'
    show validDid, isGameKey;

import 'hub/analytics/analytics.dart'
    show
        PlayEventIngest,
        RuntimeSampleIngest,
        playMaxBodyBytes,
        runtimeMaxBodyBytes;
import 'policy_store.dart';
import 'worker_http_service.dart';
import 'authority_records.dart';
import 'game_authority_accounts.dart';
import 'ident/guest_identity.dart' show GuestAccountException;
import 'ident/guest_repo.dart' show GuestRepoException;

/// Parses `WORKER_INTERNAL_TOKENS` (`node1:secret1,node2:secret2`) and optional
/// single-token `WORKER_INTERNAL_TOKEN` (`default:secret`) from [env].
///
/// In production (`isProduction == true`), every configured secret must be at
/// least 32 characters.
Map<String, String> parseWorkerInternalTokens(
  Map<String, String> env, {
  required bool isProduction,
}) {
  final tokens = <String, String>{};
  final rawList = (env['WORKER_INTERNAL_TOKENS'] ?? '').trim();
  if (rawList.isNotEmpty) {
    for (final entry in rawList.split(',')) {
      final trimmed = entry.trim();
      if (trimmed.isEmpty) continue;
      final colon = trimmed.indexOf(':');
      if (colon <= 0 || colon == trimmed.length - 1) {
        throw const FormatException(
          'WORKER_INTERNAL_TOKENS entries must have the form <nodeId>:<secret>',
        );
      }
      final nodeId = trimmed.substring(0, colon).trim();
      final secret = trimmed.substring(colon + 1).trim();
      if (nodeId.isEmpty || secret.isEmpty) {
        throw const FormatException(
          'WORKER_INTERNAL_TOKENS entries must have non-empty nodeId and secret',
        );
      }
      if (isProduction && secret.length < 32) {
        throw FormatException(
          'WORKER_INTERNAL_TOKENS secret for "$nodeId" must be at least 32 characters in production',
        );
      }
      tokens[nodeId] = secret;
    }
  }
  final single = (env['WORKER_INTERNAL_TOKEN'] ?? '').trim();
  if (single.isNotEmpty) {
    if (isProduction && single.length < 32) {
      throw const FormatException(
        'WORKER_INTERNAL_TOKEN must be at least 32 characters in production',
      );
    }
    tokens.putIfAbsent('default', () => single);
  }
  return tokens;
}

/// Only named worker credentials explicitly assigned to a game can invoke
/// its HTTP grants. Neither the game record nor the RPC selects the worker.
Map<String, Set<String>> parseWorkerHttpScopes(
  String? raw,
  Map<String, String> workers,
) {
  if (raw == null) return const {};
  final value = jsonDecode(raw);
  if (value is! Map || workers.values.toSet().length != workers.length) {
    throw const FormatException(
      'Expected WORKER_HTTP_SCOPES and unique worker tokens.',
    );
  }
  final scopes = <String, Set<String>>{};
  for (final entry in value.entries) {
    final games = entry.value;
    if (!workers.containsKey(entry.key) || games is! List) {
      throw const FormatException('Invalid WORKER_HTTP_SCOPES assignment.');
    }
    for (final game in games) {
      final parts = game is String ? game.split('/') : const <String>[];
      if (parts.length != 3 ||
          parts[0] != 'g' ||
          !validDid(parts[1]) ||
          !isGameKey(parts[2])) {
        throw const FormatException(
          'Expected an exact game scope in WORKER_HTTP_SCOPES.',
        );
      }
      (scopes[entry.key] ??= <String>{}).add(game);
    }
  }
  return scopes;
}

/// Authenticated worker routes. Each listener serves its configured role.
class WorkerInternalApi {
  WorkerInternalApi({
    required PolicyStore store,
    required this.workerTokens,
    this.playEvents,
    this.runtimeSamples,
    this.runtimeNodes,
  }) : workerHttp = null,
       httpScopes = const {},
       publisherToken = null,
       operatorToken = null,
       writer = null,
       moderation = store,
       authorities = null,
       pdsUrl = null,
       maxIssuesPerScopeHourly = 0,
       maxIssuesPerNodeHourly = 0,
       log = null;

  WorkerInternalApi.withAuthorities({
    required GameAuthorityAccounts authorities,
    required this.writer,
    this.workerHttp,
    this.httpScopes = const {},
    this.publisherToken,
    this.operatorToken,
    required this.workerTokens,
    Uri? pdsUrl,
    this.maxIssuesPerScopeHourly = 30,
    this.maxIssuesPerNodeHourly = 200,
    this.log,
    this.playEvents,
    this.runtimeSamples,
    this.runtimeNodes,
  }) : authorities = authorities,
       moderation = null,
       pdsUrl = pdsUrl ?? authorities.tokenIssuer?.pdsUrl;

  final WorkerHttpService? workerHttp;
  final Map<String, Set<String>> httpScopes;
  final String? publisherToken, operatorToken;
  final AuthorityRecordWriter? writer;
  final PolicyStore? moderation;
  final Map<String, String> workerTokens;
  final GameAuthorityAccounts? authorities;
  final Uri? pdsUrl;
  final int maxIssuesPerScopeHourly;
  final int maxIssuesPerNodeHourly;
  final void Function(String message)? log;

  /// Where browser play events are accepted, when analytics is configured.
  /// Null disables the route: the gateway gets a 404 and reports nothing.
  final PlayEventIngest? playEvents;

  /// Where enrolled runtimes send their connection samples, and where the
  /// daily pseudonym secrets are issued. Null disables the route and leaves
  /// the moderation snapshot without day secrets.
  final RuntimeSampleIngest? runtimeSamples;

  /// The worker node IDs that count as runtimes
  /// (`hub.analytics.runtimeNodes`). Null means unrestricted: every node
  /// with a token is treated as one, which is the behaviour before the
  /// setting existed. With a list, only those nodes may post samples or
  /// receive the daily pseudonym secret; every other authenticated worker
  /// gets 403 on the sample route and no `analyticsDayKeys` in its snapshot.
  final List<String>? runtimeNodes;

  /// Whether [nodeId] is a runtime: always true when no list is configured.
  bool _isRuntime(String nodeId) =>
      runtimeNodes == null || runtimeNodes!.contains(nodeId);

  static const int _maxBodyBytes = 8 * 1024;
  static const Duration _rateWindow = Duration(hours: 1);

  final _scopeIssues = <String, List<int>>{};
  final _nodeIssues = <String, List<int>>{};

  Future<bool> handle(HttpRequest request) async {
    final path = request.uri.path;
    final operator = path == '/internal/operator/worker-http';
    final controlToken = operator ? operatorToken : publisherToken;
    final authorityLookup = path == '/internal/publisher/game-authority';
    if (controlToken != null &&
        ((authorityLookup && authorities != null) ||
            (workerHttp != null &&
                (operator || path == '/internal/publisher/secret')))) {
      final auth = request.headers.value(HttpHeaders.authorizationHeader) ?? '';
      if (!_constantTimeEquals(auth, 'Bearer $controlToken')) {
        await _json(request, 401, {'error': 'unauthorized'});
      } else if (request.method != 'POST') {
        await _json(request, 405, {'error': 'method_not_allowed'});
      } else {
        final body = await _readBoundedJson(request, 16 * 1024);
        try {
          if (body == null) throw const FormatException();
          final Map<String, dynamic> result;
          if (authorityLookup) {
            final scope = body['scope'];
            if (scope is! String) throw const FormatException();
            result = {'authorityDid': await authorities!.lookup(scope)};
          } else if (operator) {
            final actor = body.remove('actor');
            if (!validDid(actor)) throw const FormatException();
            result = workerHttp!.controls.command(actor, body);
          } else {
            if (body['publisher'] is! String) throw const FormatException();
            result = await workerHttp!.manage(body['publisher'], body);
          }
          await _json(request, 200, result);
        } on FormatException {
          await _json(request, 400, {'error': 'invalid_request'});
        } on GameAuthorityException catch (e) {
          await _json(request, e.status, {'error': e.code});
        }
      }
      return true;
    }
    if (!((moderation != null && path == '/internal/worker/moderation') ||
        (playEvents != null && path == '/internal/worker/play-events') ||
        (runtimeSamples != null &&
            path == '/internal/worker/runtime-samples') ||
        (authorities != null &&
            (path == '/internal/worker/authority' ||
                path == '/internal/worker/records' ||
                path == '/internal/worker/checkpoint' ||
                (path == '/internal/worker/http' && workerHttp != null))))) {
      return false;
    }
    final nodeId = _authenticate(request);
    if (nodeId == null) {
      await _json(request, 401, {
        'error': 'unauthorized',
        'message': 'valid worker internal token required',
      });
      return true;
    }
    if (path == '/internal/worker/moderation') {
      await _handleModeration(request, nodeId);
      return true;
    }
    if (path == '/internal/worker/play-events') {
      await _handlePlayEvents(request);
      return true;
    }
    if (path == '/internal/worker/runtime-samples') {
      await _handleRuntimeSamples(request, nodeId);
      return true;
    }
    await _handleAuthority(request, nodeId);
    return true;
  }

  /// `POST /internal/worker/runtime-samples`. Authenticated above; the
  /// authenticated node ID is the sample `source`, so a runtime can never
  /// write another runtime's live state. A malformed batch is a 400: the
  /// caller is operator-enrolled and a shape error is a deployment bug, not
  /// a player's browser. A valid batch is applied atomically (dedup key
  /// included) and answered 200 with the counts.
  ///
  /// With `hub.analytics.runtimeNodes` configured, an authenticated node not
  /// on the list is 403: holding a worker token makes a node a worker, not a
  /// runtime. The refusal is logged, since a node that believes it is a
  /// runtime is a deployment mistake.
  Future<void> _handleRuntimeSamples(HttpRequest request, String nodeId) async {
    if (request.method != 'POST') {
      await _json(request, 405, {'error': 'method_not_allowed'});
      return;
    }
    if (!_isRuntime(nodeId)) {
      log?.call('analytics: runtime sample refused (not a runtime): $nodeId');
      await _json(request, 403, {'error': 'not_a_runtime'});
      return;
    }
    final body = await _readBoundedText(request, runtimeMaxBodyBytes);
    if (body == null) {
      await _json(request, 400, {'error': 'invalid_request'});
      return;
    }
    final result = runtimeSamples!.accept(nodeId, body);
    if (!result.ok) {
      await _json(request, 400, {'error': result.error});
      return;
    }
    await _json(request, 200, {
      'applied': result.applied,
      'duplicates': result.duplicates,
      'rejected': result.rejected,
    });
  }

  /// `POST /internal/worker/play-events`. Authenticated above. Every
  /// authenticated request gets a 204 whatever the body held: the gateway
  /// forwards on a player's behalf, and a collector problem must never
  /// reach the player as an error or a retry. The body is not logged.
  Future<void> _handlePlayEvents(HttpRequest request) async {
    if (request.method != 'POST') {
      await _json(request, 405, {'error': 'method_not_allowed'});
      return;
    }
    final body = await _readBoundedText(request, playMaxBodyBytes);
    if (body == null) {
      log?.call('analytics: play batch rejected (size)');
    } else {
      final result = playEvents!.accept(body);
      log?.call(
        'analytics: play batch ${result.accepted} accepted, '
        '${result.rejected} rejected',
      );
    }
    request.response.statusCode = HttpStatus.noContent;
    request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    await request.response.close();
  }

  /// Reads up to [maxBytes] of the body as text; null when longer or when
  /// the client stalls. Unlike [_readBoundedJson] this does not parse: the
  /// play-event decoder is the only thing that interprets the body, so
  /// there is exactly one validator.
  static Future<String?> _readBoundedText(
    HttpRequest request,
    int maxBytes,
  ) async {
    final bytes = <int>[];
    try {
      await for (final chunk in request.timeout(const Duration(seconds: 10))) {
        if (bytes.length + chunk.length > maxBytes) return null;
        bytes.addAll(chunk);
      }
    } on TimeoutException {
      return null;
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  String? _authenticate(HttpRequest request) {
    if (workerTokens.isEmpty) return null;
    final auth =
        request.headers.value(HttpHeaders.authorizationHeader)?.trim() ?? '';
    if (!auth.startsWith('Bearer ')) return null;
    final provided = auth.substring(7).trim();
    if (provided.isEmpty) return null;
    String? matchedNode;
    for (final entry in workerTokens.entries) {
      if (_constantTimeEquals(provided, entry.value)) {
        matchedNode = entry.key;
      }
    }
    return matchedNode;
  }

  Future<void> _handleModeration(HttpRequest request, String nodeId) async {
    if (request.method != 'GET') {
      await _json(request, 405, {'error': 'method_not_allowed'});
      return;
    }
    final store = moderation!;
    final rev = store.moderationRevision();
    final sinceRaw = request.uri.queryParameters['since']?.trim();
    // Only a runtime is issued the daily pseudonym secret, so only a runtime
    // may force a fresh snapshot by naming a day. A worker that is not on the
    // runtime list gets the plain snapshot.
    final runtime = _isRuntime(nodeId);
    final analyticsDay = request.uri.queryParameters['analyticsDay'];
    final dayMatches =
        runtimeSamples == null ||
        analyticsDay == null ||
        !runtime ||
        analyticsDay == runtimeSamples!.today;
    if (dayMatches && sinceRaw != null && int.tryParse(sinceRaw) == rev) {
      request.response.statusCode = HttpStatus.notModified;
      request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      await request.response.close();
      return;
    }
    final blocks = store.listModerationBlocks();
    final blockedDids = <String>[];
    final blockedGames = <String>[];
    for (final row in blocks) {
      if (row['kind'] == 'did') {
        blockedDids.add(row['target'] as String);
      } else if (row['kind'] == 'game') {
        blockedGames.add(row['target'] as String);
      }
    }
    final approvedDidWeb = [
      for (final row in store.listApprovedDidWeb()) row['target'] as String,
    ];
    final realtimeEnabledGames = [
      for (final row in store.listRealtimeGrants(enabledOnly: true))
        row['gameUri'] as String,
    ];
    // Daily pseudonym secrets ride along with the snapshot an enrolled
    // runtime already polls, so no extra round trip or endpoint is needed
    // to rotate at UTC midnight: the runtime keeps the two most recent days
    // and drops the rest. Absent when runtime analytics is not configured,
    // and absent for a worker that is not on `runtimeNodes`: the secret is
    // what turns a DID into the pseudonym the store holds, so a node that
    // only reads moderation policy has no business receiving it.
    final dayKeys = runtime && runtimeSamples != null
        ? runtimeSamples!.dayKeysFor(runtimeSamples!.today)
        : null;
    await _json(request, 200, {
      'revision': rev,
      'blockedDids': blockedDids,
      'blockedGames': blockedGames,
      'approvedDidWeb': approvedDidWeb,
      'realtimeEnabledGames': realtimeEnabledGames,
      if (dayKeys != null && dayKeys.isNotEmpty) 'analyticsDayKeys': dayKeys,
    });
  }

  Future<void> _handleAuthority(HttpRequest request, String nodeId) async {
    if (request.method != 'POST') {
      await _json(request, 405, {'error': 'method_not_allowed'});
      return;
    }
    final outbound = request.uri.path == '/internal/worker/http';
    final writing = request.uri.path == '/internal/worker/records';
    final checkpointing = request.uri.path == '/internal/worker/checkpoint';
    final body = await _readBoundedJson(
      request,
      writing || checkpointing
          ? 192 * 1024
          : outbound
          ? 64 * 1024
          : _maxBodyBytes,
    );
    if (body == null) {
      await _json(request, 400, {'error': 'invalid_request'});
      return;
    }
    final scope = body['scope'];
    final provision = body['provision'] == true;
    final ensure = body['ensure'] == true && !provision;
    if (scope is! String) {
      await _json(request, 400, {'error': 'invalid_scope'});
      return;
    }
    try {
      final authorities = this.authorities!;
      bool allowIssue() =>
          _allowRate(_scopeIssues, scope, maxIssuesPerScopeHourly) &&
          _allowRate(_nodeIssues, nodeId, maxIssuesPerNodeHourly);
      if (outbound) {
        if (httpScopes[nodeId]?.contains(scope) != true) {
          workerHttp!.controls.deny(
            'unassigned',
            nodeId,
            'worker_scope_denied',
          );
          throw const GameAuthorityException(403, 'worker_scope_denied');
        }
        try {
          await _json(
            request,
            200,
            await workerHttp!.dispatch(
              scope,
              body,
              worker: nodeId,
              lookup: authorities.lookup,
            ),
          );
        } on FormatException {
          await _json(request, 400, {'error': 'invalid_request'});
        }
        return;
      }
      if (checkpointing) {
        final worldKey = body['worldKey'];
        if (worldKey is! String || !isAuthorityWorldKey(worldKey)) {
          await _json(request, 400, {'error': 'invalid_world_key'});
          return;
        }
        final existingDid = await authorities.lookup(scope);
        final op = body['op'];
        if (op == 'load') {
          if (existingDid == null) {
            await _json(request, 200, {'checkpoint': null});
            return;
          }
          final saved = authorities.store.loadWorldCheckpoint(scope, worldKey);
          await _json(request, 200, {
            'checkpoint': saved == null ? null : base64Encode(saved.bytes),
            if (saved != null) 'isBinary': saved.isBinary,
          });
          return;
        }
        if (op == 'save') {
          if (existingDid == null) {
            await _json(request, 404, {'error': 'not_provisioned'});
            return;
          }
          final rawBytes = body['bytes'];
          if (rawBytes is! String) {
            await _json(request, 400, {'error': 'invalid_checkpoint'});
            return;
          }
          final Uint8List decoded;
          try {
            decoded = Uint8List.fromList(base64Decode(rawBytes));
          } on FormatException {
            await _json(request, 400, {'error': 'invalid_checkpoint'});
            return;
          }
          if (decoded.length > 64 * 1024) {
            await _json(request, 413, {'error': 'checkpoint_too_large'});
            return;
          }
          authorities.store.saveWorldCheckpoint(
            scope: scope,
            worldKey: worldKey,
            bytes: decoded,
            isBinary: body['isBinary'] != false,
          );
          await _json(request, 200, {'ok': true});
          return;
        }
        await _json(request, 400, {'error': 'invalid_request'});
        return;
      }
      if (writing) {
        await writer!.commit(
          scope,
          body['worldKey'],
          body['writes'],
          allowIssue: allowIssue,
        );
        await _json(request, 200, {'ok': true});
        return;
      }
      if (provision) {
        await _json(request, 400, {'error': 'use_record_operations'});
        return;
      }
      final did = await authorities.lookup(scope);
      final resolvedPds = pdsUrl;
      if (resolvedPds == null) {
        await _json(request, 503, {'error': 'authority_pds_unconfigured'});
        return;
      }
      if (ensure && did == null && !allowIssue()) {
        await _json(request, 429, {'error': 'rate_limited'});
        return;
      }
      final resolved =
          did ?? (ensure ? await authorities.ensureGameAuthority(scope) : null);
      if (resolved == null) {
        await _json(request, 404, {'error': 'not_provisioned'});
        return;
      }
      await _json(request, 200, {
        'did': resolved,
        'pdsUrl': resolvedPds.toString(),
      });
    } on GameAuthorityException catch (error) {
      await _json(request, error.status, {'error': error.code});
    } on GuestAccountException catch (error) {
      log?.call('authority creation failed for $scope ($nodeId): $error');
      await _json(request, 502, {'error': 'pds_account_creation_failed'});
    } on GuestRepoException catch (error) {
      log?.call('authority reissue failed for $scope ($nodeId): $error');
      await _json(request, 502, {'error': 'pds_token_issue_failed'});
    }
  }

  bool _allowRate(Map<String, List<int>> buckets, String key, int maxPerHour) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final cutoff = now - _rateWindow.inMilliseconds;
    final list = buckets.putIfAbsent(key, () => <int>[]);
    list.removeWhere((t) => t <= cutoff);
    if (list.length >= maxPerHour) return false;
    list.add(now);
    if (buckets.length > 2048) {
      buckets.remove(buckets.keys.first);
    }
    return true;
  }

  static Future<Map<String, dynamic>?> _readBoundedJson(
    HttpRequest request,
    int maxBytes,
  ) async {
    final bytes = <int>[];
    await for (final chunk in request.timeout(const Duration(seconds: 10))) {
      if (bytes.length + chunk.length > maxBytes) return null;
      bytes.addAll(chunk);
    }
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _json(
    HttpRequest request,
    int status,
    Map<String, dynamic> body,
  ) async {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    request.response.write(jsonEncode(body));
    await request.response.close();
  }

  static bool _constantTimeEquals(String a, String b) {
    final ab = utf8.encode(a);
    final bb = utf8.encode(b);
    var diff = ab.length ^ bb.length;
    final len = ab.length < bb.length ? ab.length : bb.length;
    for (var i = 0; i < len; i++) {
      diff |= ab[i] ^ bb[i];
    }
    return diff == 0;
  }
}
