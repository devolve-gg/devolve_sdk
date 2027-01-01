import 'dart:convert';
import 'dart:io';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:http/http.dart' as http;
import 'package:sqlite3/sqlite3.dart';

import 'game_authority_accounts.dart';

/// Validate at both ends of the AppView -> authority connection. The actor
/// is passed separately by the authenticated AppView.
String workerHttpTarget(Json input) {
  final fields = switch (input['action']) {
    'pause' => {'reason'},
    'resume' => {'revision'},
    'status' => <String>{},
    'audit' => {'limit', 'before'},
    _ => throw const FormatException(),
  };
  if (input.keys.any((k) => !{'action', 'target', ...fields}.contains(k))) {
    throw const FormatException();
  }
  if (fields.contains('reason') &&
      !{'incident', 'cost', 'abuse', 'maintenance'}.contains(input['reason'])) {
    throw const FormatException();
  }
  if (fields.contains('revision') &&
      (input['revision'] is! int || input['revision'] < 0)) {
    throw const FormatException();
  }
  for (final key in ['limit', 'before']) {
    if (input.containsKey(key) &&
        (input[key] is! int ||
            input[key] < 1 ||
            (key == 'limit' && input[key] > 100))) {
      throw const FormatException();
    }
  }
  final target = input['target'];
  if (target == 'global') return 'global';
  if (target is! String || !target.startsWith('at://')) {
    throw const FormatException();
  }
  final parts = target.substring(5).split('/');
  if (parts.length != 3 ||
      !validDid(parts[0]) ||
      parts[1] != catalogCollection ||
      !isGameKey(parts[2])) {
    throw const FormatException();
  }
  return 'g/${parts[0]}/${parts[2]}';
}

typedef HttpRevision = (int, int);

/// Single authority process per database. Never yield between checking the
/// revision, reserving the audit row and starting the provider request.
class WorkerHttpControls {
  WorkerHttpControls(this.db) {
    db.execute('''
      CREATE TABLE IF NOT EXISTS worker_http_switch (
        scope TEXT PRIMARY KEY, paused INTEGER NOT NULL, revision INTEGER NOT NULL,
        changed_at INTEGER NOT NULL, actor TEXT NOT NULL, reason TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS worker_http_audit (
        id INTEGER PRIMARY KEY AUTOINCREMENT, scope TEXT NOT NULL,
        timestamp INTEGER NOT NULL, kind TEXT NOT NULL, details TEXT NOT NULL,
        outcome TEXT NOT NULL, status INTEGER, elapsed_ms INTEGER,
        bucket TEXT UNIQUE, occurrences INTEGER NOT NULL DEFAULT 1
      );
      CREATE INDEX IF NOT EXISTS http_scope_events ON worker_http_audit(scope,id);
      CREATE INDEX IF NOT EXISTS http_event_age ON worker_http_audit(kind,timestamp);
      CREATE INDEX IF NOT EXISTS http_pending ON worker_http_audit(id) WHERE outcome='pending';
      UPDATE worker_http_audit SET outcome='outcome_unknown' WHERE outcome='pending';
    ''');
    _prune();
  }

  final Database db;
  final _active = <int, ({String scope, http.Client client})>{};
  bool _halted = false;
  int _nextPrune = 0;
  int _insertions = 0;
  int get _now => DateTime.now().millisecondsSinceEpoch;

  void _prune() {
    final now = _now;
    if (now < _nextPrune && _insertions < 1000) return;
    _insertions = 0;
    _nextPrune = now + 60000;
    for (final kind in ['control', 'attempt', 'denied']) {
      final cutoff =
          now - Duration(days: kind == 'control' ? 90 : 7).inMilliseconds;
      db.execute(
        '''DELETE FROM worker_http_audit WHERE id IN (
        SELECT id FROM worker_http_audit WHERE kind=? AND timestamp<? AND outcome!='pending'
        ORDER BY timestamp LIMIT 2000)''',
        [kind, cutoff],
      );
    }
    db.execute('''DELETE FROM worker_http_audit WHERE id IN (
      SELECT id FROM worker_http_audit WHERE id <= (SELECT max(id)-1000000 FROM worker_http_audit)
      AND kind!='control' AND outcome!='pending' LIMIT 2000)''');
  }

  void _cancel(String scope) {
    for (final entry in _active.values) {
      if (scope == 'global' || scope == entry.scope) {
        try {
          entry.client.close();
        } catch (_) {
          // Revision checks still suppress delivery if cancellation fails.
        }
      }
    }
  }

  Never _unavailable() {
    if (!_halted) {
      _halted = true;
      _cancel('global');
      stderr.writeln(
        'Authority worker HTTP suspended due to storage failure. Repair storage and restart.',
      );
    }
    throw const GameAuthorityException(503, 'http_storage_unavailable');
  }

  T _transaction<T>(T Function() run) {
    try {
      db.execute('BEGIN IMMEDIATE');
      try {
        final value = run();
        db.execute('COMMIT');
        return value;
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
    } on SqliteException {
      _unavailable();
    }
  }

  Json _state(String scope) {
    final row = db.select('SELECT * FROM worker_http_switch WHERE scope=?', [
      scope,
    ]).firstOrNull;
    return {
      'paused': row?['paused'] == 1,
      'revision': row?['revision'] ?? 0,
      if (row != null) ...{
        'changedAt': row['changed_at'],
        'actor': row['actor'],
        'reason': row['reason'],
      },
    };
  }

  HttpRevision check(String scope, [HttpRevision? expected]) {
    if (_halted) _unavailable();
    try {
      final all = _state('global'), game = _state(scope);
      final revision = (all['revision'] as int, game['revision'] as int);
      if (all['paused'] == true ||
          game['paused'] == true ||
          (expected != null && revision != expected)) {
        throw const GameAuthorityException(403, 'http_paused');
      }
      return revision;
    } on SqliteException {
      _unavailable();
    }
  }

  Json command(String actor, Json input) {
    final scope = workerHttpTarget(input);
    final action = input['action'];
    try {
      _prune();
      if (action == 'audit') return _audit(scope, input);
      if (action == 'pause' || action == 'resume') {
        final pause = action == 'pause';
        if (!pause && _halted) _unavailable();
        _transaction(() {
          final old = _state(scope);
          if (!pause && input['revision'] != old['revision']) {
            throw const GameAuthorityException(409, 'stale_revision');
          }
          if (old['paused'] == pause) return;
          final revision = (old['revision'] as int) + 1;
          final now = _now;
          final reason = input['reason'] ?? 'resume';
          db.execute(
            'INSERT OR REPLACE INTO worker_http_switch VALUES (?,?,?,?,?,?)',
            [scope, pause ? 1 : 0, revision, now, actor, reason],
          );
          _event(scope, now, 'control', action, {
            'actor': actor,
            'reason': reason,
            'previousPaused': old['paused'],
            'paused': pause,
            'revision': revision,
          });
        });
        if (pause) _cancel(scope);
      }
      final all = _state('global');
      final game = scope == 'global' ? null : _state(scope);
      return {
        'target': input['target'],
        'global': all,
        'game': ?game,
        'effectivePaused':
            _halted || all['paused'] == true || game?['paused'] == true,
        'storageHalted': _halted,
        'outstanding': _active.values
            .where((v) => scope == 'global' || v.scope == scope)
            .length,
        if (game == null)
          'pausedGames': db
              .select(
                "SELECT COUNT(*) AS n FROM worker_http_switch WHERE scope!='global' AND paused=1",
              )
              .single['n'],
      };
    } on SqliteException {
      _unavailable();
    }
  }

  Json _audit(String scope, Json input) {
    final limit = input['limit'] as int? ?? 50;
    final where = scope == 'global' ? '1' : "scope IN (?, 'global')";
    final args = [if (scope != 'global') scope];
    final rows = db.select(
      'SELECT * FROM worker_http_audit WHERE $where AND id<? ORDER BY id DESC LIMIT ?',
      [...args, input['before'] ?? 0x7fffffffffffffff, limit + 1],
    );
    return {
      'earliestTimestamp': db
          .select(
            'SELECT timestamp FROM worker_http_audit WHERE $where ORDER BY id LIMIT 1',
            args,
          )
          .firstOrNull?['timestamp'],
      'events': [
        for (final r in rows.take(limit))
          {
            'id': r['id'],
            'scope': r['scope'],
            'timestamp': r['timestamp'],
            'kind': r['kind'],
            'outcome': r['outcome'],
            'count': r['occurrences'],
            'status': ?r['status'],
            'elapsedMs': ?r['elapsed_ms'],
            ...jsonDecode(r['details'] as String) as Map,
          },
      ],
      if (rows.length > limit) 'nextBefore': rows[limit - 1]['id'],
    };
  }

  int _event(
    String scope,
    int now,
    String kind,
    String outcome,
    Json details, {
    String? bucket,
  }) {
    // An UPSERT on an AUTOINCREMENT table consumes an ID even on conflict.
    // Repeated denials must not evict unrelated history by advancing IDs.
    if (bucket != null) {
      db.execute(
        'UPDATE worker_http_audit SET occurrences=occurrences+1 WHERE bucket=?',
        [bucket],
      );
      if (db.updatedRows == 1) return 0;
    }
    _insertions++;
    db.execute(
      '''INSERT INTO worker_http_audit(scope,timestamp,kind,outcome,details,bucket)
      VALUES(?,?,?,?,?,?)''',
      [scope, now, kind, outcome, jsonEncode(details), bucket],
    );
    return db.lastInsertRowId;
  }

  void deny(String scope, String worker, String reason) {
    if (_halted) return;
    try {
      _prune();
      final minute = _now ~/ 60000;
      _event(scope, minute * 60000, 'denied', reason, {
        'worker': worker,
      }, bucket: hashJson([scope, minute, worker, reason]));
    } on SqliteException {
      _unavailable();
    }
  }

  int begin(
    String scope,
    HttpRevision revision,
    String worker,
    Json rule,
    http.Client transport,
    void Function() debit,
  ) {
    final id = _transaction(() {
      check(scope, revision);
      _prune();
      debit();
      return _event(scope, _now, 'attempt', 'pending', {
        'worker': worker,
        'moduleCid': rule['moduleCid'],
        'grant': hashJson(rule),
        'method': rule['method'],
        'host': Uri.parse(rule['url']).host,
        'credentialed': rule['auth'] != null,
      });
    });
    _active[id] = (scope: scope, client: transport);
    return id;
  }

  void finish(int id, String outcome, int? status, int elapsed) {
    _active.remove(id);
    try {
      db.execute(
        'UPDATE worker_http_audit SET outcome=?,status=?,elapsed_ms=? WHERE id=?',
        [outcome, status, elapsed, id],
      );
      if (db.updatedRows != 1) _unavailable();
    } on SqliteException {
      _unavailable();
    }
  }
}
