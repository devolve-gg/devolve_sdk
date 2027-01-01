import 'package:sqlite3/sqlite3.dart';

import 'sqlite_database.dart';

void initializePolicy(Database db) {
  db.execute('''
      CREATE TABLE IF NOT EXISTS moderation_blocks (
        kind       TEXT NOT NULL CHECK (kind IN ('did', 'game')),
        target     TEXT NOT NULL,
        note       TEXT NOT NULL DEFAULT '',
        updated_at INTEGER NOT NULL,
        PRIMARY KEY (kind, target)
      );
    ''');
  db.execute('''
      CREATE TABLE IF NOT EXISTS approved_did_web (
        did        TEXT PRIMARY KEY,
        note       TEXT NOT NULL DEFAULT '',
        updated_at INTEGER NOT NULL
      );
    ''');
  db.execute('''
      CREATE TABLE IF NOT EXISTS realtime_grants (
        game_uri      TEXT PRIMARY KEY,
        publisher_did TEXT NOT NULL,
        tier          TEXT NOT NULL DEFAULT 'free' CHECK (tier IN ('free')),
        enabled       INTEGER NOT NULL DEFAULT 1,
        updated_at    INTEGER NOT NULL
      );
    ''');
  db.execute(
    'CREATE INDEX IF NOT EXISTS realtime_grants_publisher_idx ON realtime_grants (publisher_did);',
  );
  db.execute(
    'CREATE TABLE IF NOT EXISTS policy_revision (id INTEGER PRIMARY KEY CHECK(id = 1), revision INTEGER NOT NULL)',
  );
  db.execute('INSERT OR IGNORE INTO policy_revision VALUES (1, ?)', [
    DateTime.now().microsecondsSinceEpoch,
  ]);
  for (final table in [
    'moderation_blocks',
    'approved_did_web',
    'realtime_grants',
  ]) {
    for (final operation in ['INSERT', 'UPDATE', 'DELETE']) {
      db.execute(
        'CREATE TRIGGER IF NOT EXISTS ${table}_$operation AFTER $operation ON $table BEGIN UPDATE policy_revision SET revision = revision + 1 WHERE id = 1; END',
      );
    }
  }
}

/// Thrown when a publisher tries to enable Managed Realtime on more free-tier
/// games than allowed.
final class RealtimeGrantLimitException implements Exception {
  const RealtimeGrantLimitException(this.maxFreeGames);
  final int maxFreeGames;
  @override
  String toString() =>
      'Free tier supports up to $maxFreeGames enabled games per publisher';
}

class PolicyReader with PolicyStore {
  PolicyReader.open(String path)
    : policyDb = openSqliteDatabase(path, mode: OpenMode.readOnly) {
    moderationRevision(); // Refuse a missing or unmigrated policy volume at startup.
  }
  @override
  final Database policyDb;
  void close() => policyDb.dispose();
}

mixin PolicyStore {
  Database get policyDb;

  int moderationRevision() =>
      policyDb
              .select('SELECT revision FROM policy_revision WHERE id = 1')
              .single['revision']
          as int;
  // ---- Approved did:web publishers ----------------------------------------

  bool isDidWebApproved(String did) => policyDb.select(
    'SELECT 1 FROM approved_did_web WHERE did = ? LIMIT 1;',
    [did],
  ).isNotEmpty;

  void approveDidWeb(String did, {String note = ''}) {
    policyDb.execute(
      'INSERT INTO approved_did_web (did, note, updated_at)'
      ' VALUES (?, ?, ?)'
      ' ON CONFLICT(did) DO UPDATE SET'
      ' note = excluded.note, updated_at = excluded.updated_at;',
      [did, note, DateTime.now().millisecondsSinceEpoch ~/ 1000],
    );
  }

  void revokeDidWeb(String did) {
    policyDb.execute('DELETE FROM approved_did_web WHERE did = ?;', [did]);
  }

  List<Map<String, dynamic>> listApprovedDidWeb() => [
    for (final row in policyDb.select(
      'SELECT did, note, updated_at FROM approved_did_web'
      ' ORDER BY updated_at DESC;',
    ))
      {
        'kind': 'allow_did_web',
        'target': row['did'] as String,
        'note': row['note'] as String,
        'updatedAt': row['updated_at'] as int,
      },
  ];

  // ---- Moderation blocks --------------------------------------------------

  bool isDidBlocked(String did) => policyDb.select(
    "SELECT 1 FROM moderation_blocks WHERE kind = 'did' AND target = ? LIMIT 1;",
    [did],
  ).isNotEmpty;

  bool isGameBlocked(String gameUri) => policyDb.select(
    "SELECT 1 FROM moderation_blocks WHERE kind = 'game' AND target = ? LIMIT 1;",
    [gameUri],
  ).isNotEmpty;

  void setModerationBlock({
    required String kind,
    required String target,
    String note = '',
  }) {
    if (kind != 'did' && kind != 'game') {
      throw ArgumentError.value(kind, 'kind', 'must be did or game');
    }
    policyDb.execute(
      'INSERT INTO moderation_blocks (kind, target, note, updated_at)'
      ' VALUES (?, ?, ?, ?)'
      ' ON CONFLICT(kind, target) DO UPDATE SET'
      ' note = excluded.note, updated_at = excluded.updated_at;',
      [kind, target, note, DateTime.now().millisecondsSinceEpoch ~/ 1000],
    );
  }

  void removeModerationBlock({required String kind, required String target}) {
    policyDb.execute(
      'DELETE FROM moderation_blocks WHERE kind = ? AND target = ?;',
      [kind, target],
    );
  }

  List<Map<String, dynamic>> listModerationBlocks({String? kind}) {
    final rows = kind == null
        ? policyDb.select(
            'SELECT kind, target, note, updated_at FROM moderation_blocks'
            ' ORDER BY updated_at DESC;',
          )
        : policyDb.select(
            'SELECT kind, target, note, updated_at FROM moderation_blocks'
            ' WHERE kind = ? ORDER BY updated_at DESC;',
            [kind],
          );
    return [
      for (final row in rows)
        {
          'kind': row['kind'] as String,
          'target': row['target'] as String,
          'note': row['note'] as String,
          'updatedAt': row['updated_at'] as int,
        },
    ];
  }

  // ---- Managed Realtime opt-in grants (Free Tier) -------------------------

  static const int maxFreeGamesPerPublisher = 3;

  bool isRealtimeEnabled(String gameUri) => policyDb.select(
    'SELECT 1 FROM realtime_grants WHERE game_uri = ? AND enabled = 1 LIMIT 1;',
    [gameUri],
  ).isNotEmpty;

  Map<String, dynamic>? getRealtimeGrant(String gameUri) {
    final row = policyDb.select(
      'SELECT game_uri, publisher_did, tier, enabled, updated_at'
      ' FROM realtime_grants WHERE game_uri = ? LIMIT 1;',
      [gameUri],
    ).firstOrNull;
    if (row == null) return null;
    return _realtimeGrantRow(row);
  }

  List<Map<String, dynamic>> listRealtimeGrants({
    String? publisherDid,
    bool enabledOnly = false,
  }) {
    final where = <String>[
      if (publisherDid != null) 'publisher_did = ?',
      if (enabledOnly) 'enabled = 1',
    ];
    final args = <Object?>[?publisherDid];
    final clause = where.isEmpty ? '' : ' WHERE ${where.join(' AND ')}';
    final rows = policyDb.select(
      'SELECT game_uri, publisher_did, tier, enabled, updated_at'
      ' FROM realtime_grants$clause ORDER BY updated_at DESC;',
      args,
    );
    return [for (final row in rows) _realtimeGrantRow(row)];
  }

  /// Enables or disables Managed Realtime (Free Tier) for [gameUri].
  /// Enforces a maximum of [maxFreeGames] concurrently enabled free-tier games
  /// per [publisherDid] inside a write transaction.
  Map<String, dynamic> setRealtimeGrant({
    required String gameUri,
    required String publisherDid,
    required bool enabled,
    int maxFreeGames = maxFreeGamesPerPublisher,
    bool inTransaction = false,
  }) {
    final prefix = 'at://$publisherDid/gg.devolve.game.catalog/';
    if (!gameUri.startsWith(prefix) || gameUri.length == prefix.length) {
      throw ArgumentError.value(
        gameUri,
        'gameUri',
        'gameUri must belong to publisherDid',
      );
    }
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (!inTransaction) policyDb.execute('BEGIN IMMEDIATE;');
    try {
      if (enabled) {
        final existing = policyDb.select(
          'SELECT enabled FROM realtime_grants WHERE game_uri = ? LIMIT 1;',
          [gameUri],
        ).firstOrNull;
        final alreadyEnabled =
            existing != null && (existing['enabled'] as int) == 1;
        if (!alreadyEnabled) {
          final count =
              policyDb
                      .select(
                        'SELECT COUNT(*) AS n FROM realtime_grants'
                        ' WHERE publisher_did = ? AND enabled = 1;',
                        [publisherDid],
                      )
                      .single['n']
                  as int;
          if (count >= maxFreeGames) {
            throw RealtimeGrantLimitException(maxFreeGames);
          }
        }
      }
      policyDb.execute(
        'INSERT INTO realtime_grants (game_uri, publisher_did, tier, enabled, updated_at)'
        " VALUES (?, ?, 'free', ?, ?)"
        ' ON CONFLICT(game_uri) DO UPDATE SET'
        ' enabled = excluded.enabled, updated_at = excluded.updated_at;',
        [gameUri, publisherDid, enabled ? 1 : 0, now],
      );
      if (!inTransaction) policyDb.execute('COMMIT;');
    } catch (_) {
      if (!inTransaction) policyDb.execute('ROLLBACK;');
      rethrow;
    }
    return {
      'gameUri': gameUri,
      'publisherDid': publisherDid,
      'tier': 'free',
      'enabled': enabled,
      'updatedAt': now,
    };
  }

  static Map<String, dynamic> _realtimeGrantRow(Row row) => {
    'gameUri': row['game_uri'] as String,
    'publisherDid': row['publisher_did'] as String,
    'tier': row['tier'] as String,
    'enabled': (row['enabled'] as int) == 1,
    'updatedAt': row['updated_at'] as int,
  };
}
