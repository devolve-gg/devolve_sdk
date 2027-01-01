import 'dart:async';
import 'dart:convert';
import 'worker_http_controls.dart';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:devolve_oauth/devolve_oauth.dart' show SafeHttpClient;
import 'package:http/http.dart' as http;

import 'authority_store.dart';
import 'game_authority_accounts.dart';
import 'ident/credential_cipher.dart';

class WorkerHttpService {
  WorkerHttpService(
    this.store,
    this.cipher,
    this.loadGrants, {
    http.Client Function()? client,
  }) : controls = WorkerHttpControls(store.db),
       client =
           client ??
           (() => SafeHttpClient(
             allowRedirects: false,
             maxResponseBytes: 8192,
             timeout: const Duration(seconds: 5),
           ));

  final WorkerHttpControls controls;
  final AuthorityStore store;
  final CredentialCipher cipher;
  final Future<List<Json>> Function(String publisher, String game) loadGrants;
  final _pendingSets = <(String, String), Object>{};
  final http.Client Function() client;

  Future<List<Json>> _published(String publisher, String game) async {
    try {
      return await loadGrants(
        publisher,
        game,
      ).timeout(const Duration(seconds: 5));
    } on GameAuthorityException {
      rethrow;
    } catch (_) {
      throw const GameAuthorityException(503, 'grants_unavailable');
    }
  }

  Future<Json> manage(String publisher, Json input) async {
    final game = input['game'], name = input['name'];
    if (!validDid(publisher) || game is! String || !isGameKey(game)) {
      throw const FormatException('Invalid game.');
    }
    final scope = 'g/$publisher/$game';
    final db = store.db;
    if (input['action'] == 'list') {
      return {
        'secrets': [
          for (final r in db.select(
            'SELECT name, updated_at FROM worker_secrets WHERE scope=? ORDER BY name',
            [scope],
          ))
            {'name': r['name'], 'updatedAt': r['updated_at']},
        ],
      };
    }
    if (name is! String || !validWorkerSecretName(name)) {
      throw const FormatException('Invalid secret name.');
    }
    final key = (scope, name);
    if (input['action'] == 'remove') {
      _pendingSets.remove(key);
      db.execute('DELETE FROM worker_secrets WHERE scope=? AND name=?', [
        scope,
        name,
      ]);
      return {'ok': true};
    }
    final value = input['value'];
    final dailyLimit = input['dailyLimit'] ?? defaultWorkerSecretDailyLimit;
    if (input['action'] != 'set' ||
        dailyLimit is! int ||
        dailyLimit < 1 ||
        dailyLimit > maxWorkerSecretDailyLimit ||
        value is! String ||
        value.isEmpty ||
        value.length > 4096 ||
        value.codeUnits.any((c) => c < 33 || c > 126)) {
      throw const FormatException('Invalid secret.');
    }
    // A later removal or rotation must win while a catalog read is pending.
    final update = Object();
    _pendingSets[key] = update;
    final List<Json> approved;
    try {
      approved = secretGrants(await _published(publisher, game), name);
      if (_pendingSets[key] != update) {
        throw const GameAuthorityException(409, 'superseded');
      }
    } finally {
      if (_pendingSets[key] == update) _pendingSets.remove(key);
    }
    if (approved.isEmpty || hashJson(approved) != input['approval']) {
      throw const GameAuthorityException(409, 'destinations_changed');
    }
    final sealed = cipher
        .workerSecretCipher(scope)
        .encrypt(
          jsonEncode([scope, name, 1]),
          jsonEncode({
            'grants': approved.map(hashJson).toList(),
            'dailyLimit': dailyLimit,
            'value': value,
          }),
        );
    db.execute(
      '''INSERT INTO worker_secrets(scope, name, sealed, updated_at) VALUES (?, ?, ?, ?)
         ON CONFLICT(scope, name) DO UPDATE SET
           sealed = excluded.sealed, updated_at = excluded.updated_at''',
      [scope, name, sealed, DateTime.now().toUtc().toIso8601String()],
    );
    return {'ok': true, 'dailyLimit': dailyLimit};
  }

  Future<Json> dispatch(
    String scope,
    Json input, {
    String worker = 'local',
    Future<String?> Function(String)? lookup,
  }) async {
    try {
      return await _dispatch(scope, input, worker, lookup);
    } on GameAuthorityException catch (e) {
      if (e.code != 'external_request_failed') {
        controls.deny(scope, worker, e.code);
      }
      rethrow;
    } on FormatException {
      controls.deny(scope, worker, 'invalid_request');
      rethrow;
    }
  }

  Future<Json> _dispatch(
    String scope,
    Json input,
    String worker,
    Future<String?> Function(String)? lookup,
  ) async {
    final id = input['grant'];
    final parts = scope.split('/');
    final body = input['body'];
    if (parts.length != 3 ||
        parts.first != 'g' ||
        !validDid(parts[1]) ||
        !isGameKey(parts[2]) ||
        id is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(id) ||
        input.keys.any((k) => !{'scope', 'grant', 'body'}.contains(k)) ||
        (body != null &&
            (body is! String || utf8.encode(body).length > 8192))) {
      throw const FormatException('Invalid HTTP request.');
    }
    final revision = controls.check(scope);
    if (lookup != null) {
      if (await lookup(scope) == null) {
        throw const GameAuthorityException(403, 'unknown_game');
      }
      controls.check(scope, revision);
    }
    // Count attempts before any network or credential work, including denials.
    final minute = DateTime.now().millisecondsSinceEpoch ~/ 60000;
    store.db.execute(
      '''INSERT INTO worker_http_usage(scope, minute, calls) VALUES (?, ?, 1)
         ON CONFLICT(scope) DO UPDATE SET
           minute = excluded.minute,
           calls = CASE WHEN minute = excluded.minute THEN calls + 1 ELSE 1 END
         WHERE minute != excluded.minute OR calls < 60''',
      [scope, minute],
    );
    if (store.db.updatedRows == 0) {
      throw const GameAuthorityException(429, 'rate_limited');
    }

    // The hash selects a grant. The authority resolves every field from the
    // current catalog, even for public requests and already-running worlds.
    final grants = await _published(parts[1], parts[2]);
    final rule = grants.where((g) => hashJson(g) == id).firstOrNull;
    if (rule == null || (body != null && rule['method'] == 'GET')) {
      throw const GameAuthorityException(403, 'destination_not_approved');
    }
    controls.check(scope, revision);
    final auth = rule['auth'];
    void Function() debit = () {};
    String? secret;
    String? sealed;
    if (auth != null) {
      final name = auth['secret'] as String;
      sealed = _readSealed(scope, name);
      if (sealed == null) {
        throw const GameAuthorityException(403, 'secret_unavailable');
      }
      final saved = jsonDecode(
        cipher
            .workerSecretCipher(scope)
            .decrypt(jsonEncode([scope, name, 1]), sealed),
      );
      if (saved['grants'] is! List || !(saved['grants'] as List).contains(id)) {
        throw const GameAuthorityException(403, 'destination_not_approved');
      }
      secret = saved['value'] as String;
      final limit = saved['dailyLimit'] ?? defaultWorkerSecretDailyLimit;
      if (limit is! int || limit < 1 || limit > maxWorkerSecretDailyLimit) {
        throw const GameAuthorityException(403, 'secret_unavailable');
      }
      // Debit before dispatch. Errors and timeouts can still incur charges.
      // Rotation, revocation and new room instances cannot reset the counter.
      debit = () {
        final day = DateTime.now().millisecondsSinceEpoch ~/ 86400000;
        store.db.execute(
          '''INSERT INTO worker_secret_usage(scope,name,day,calls) VALUES (?,?,?,1)
           ON CONFLICT(scope,name) DO UPDATE SET
             day = excluded.day,
             calls = CASE WHEN day = excluded.day THEN calls + 1 ELSE 1 END
           WHERE day < excluded.day OR (day = excluded.day AND calls < ?)''',
          [scope, name, day, limit],
        );
        if (store.db.updatedRows == 0) {
          throw const GameAuthorityException(429, 'daily_limit');
        }
      };
    }
    final transport = client();
    int? attempt, status;
    var outcome = 'provider_failure';
    final watch = Stopwatch();
    try {
      final req = http.Request(rule['method'], Uri.parse(rule['url']))
        ..followRedirects = false;
      if (body is String) {
        req.headers['content-type'] = 'application/json';
        req.bodyBytes = utf8.encode(body);
      }
      if (secret != null) {
        req.headers['accept-encoding'] = 'identity';
        req.headers[auth['header']] = [
          if (auth['scheme'] != null) auth['scheme'],
          secret,
        ].join(' ');
      }
      attempt = controls.begin(scope, revision, worker, rule, transport, debit);
      watch.start();
      final reply = await response(
        transport,
        req,
        max: 8192,
        timeout: const Duration(seconds: 5),
      );
      controls.check(scope, revision);
      status = reply.statusCode;
      outcome = status >= 200 && status < 300 ? 'success' : 'provider_error';
      if (secret != null) {
        if (_readSealed(scope, auth['secret']) != sealed) {
          outcome = 'revoked';
          throw const GameAuthorityException(403, 'secret_unavailable');
        }
        final path = rule['responsePath'];
        if (path == null || reply.statusCode < 200 || reply.statusCode >= 300) {
          return {'status': reply.statusCode, 'body': ''};
        }
        outcome = 'response_rejected';
        final encoding = reply.headers['content-encoding']?.toLowerCase();
        if ((encoding != null && encoding != 'identity') ||
            _reflectsSecret(
              reply.bodyBytes,
              secret,
              req.headers[auth['header']]!,
            )) {
          throw const GameAuthorityException(502, 'external_request_failed');
        }
        final selected = _selectScalar(reply.bodyBytes, path);
        if (selected.length > 8192 ||
            _reflectsSecret(selected, secret, req.headers[auth['header']]!)) {
          throw const GameAuthorityException(502, 'external_request_failed');
        }
        outcome = 'success';
        return {'status': reply.statusCode, 'body': base64Encode(selected)};
      }
      return {
        'status': reply.statusCode,
        'body': base64Encode(reply.bodyBytes),
      };
    } catch (error) {
      if (attempt == null && error is GameAuthorityException) rethrow;
      if (error is TimeoutException) outcome = 'timeout';
      try {
        controls.check(scope, revision);
      } on GameAuthorityException {
        outcome = 'cancelled';
      }
      throw const GameAuthorityException(502, 'external_request_failed');
    } finally {
      try {
        if (attempt != null) {
          controls.finish(attempt, outcome, status, watch.elapsedMilliseconds);
        }
      } finally {
        transport.close();
      }
    }
  }

  // Only the publisher-approved scalar may leave the authority. Missing
  // fields and structured values never fall back to the entire response.
  static List<int> _selectScalar(List<int> bytes, String path) {
    Object? current = jsonDecode(utf8.decode(bytes));
    for (final part in path.substring(1).split('/')) {
      if (current is Map && current.containsKey(part)) {
        current = current[part];
      } else if (current is List &&
          RegExp(r'^(0|[1-9][0-9]{0,3})$').hasMatch(part)) {
        current = current[int.parse(part)];
      } else {
        throw const FormatException();
      }
    }
    if (current is! String && current is! num && current is! bool) {
      throw const FormatException();
    }
    return utf8.encode(jsonEncode(current));
  }

  String? _readSealed(String scope, String name) =>
      store.db.select(
            'SELECT sealed FROM worker_secrets WHERE scope=? AND name=?',
            [scope, name],
          ).firstOrNull?['sealed']
          as String?;

  // Guard against accidental echoes, including binary bodies and JSON strings.
  // A service that deliberately transforms a key can still disclose it.
  static bool _reflectsSecret(List<int> bytes, String secret, String header) {
    final text = latin1.decode(bytes);
    if (text.contains(secret) || text.contains(Uri.encodeComponent(secret))) {
      return true;
    }
    for (final value in {secret, header}) {
      final encoded = base64Encode(ascii.encode(value)).replaceAll('=', '');
      if (text.contains(encoded) ||
          text.contains(encoded.replaceAll('+', '-').replaceAll('/', '_'))) {
        return true;
      }
    }
    final escapes = RegExp(r'\\(?:u[0-9a-fA-F]{4}|["\\/])');
    return text
        .replaceAllMapped(
          escapes,
          (match) => jsonDecode('"${match[0]}"') as String,
        )
        .contains(secret);
  }
}
