import 'dart:convert';
import 'dart:math';

import 'package:devolve_publishing/devolve_publishing.dart' show hashSecret;

import 'package:sqlite3/sqlite3.dart';

import 'sqlite_database.dart';
import 'policy_store.dart';
import 'credential_store.dart';
export 'credential_store.dart' show StoredGuestCredential;

/// One `recovery_keys` row: the client-held recovery public key for a
/// device-account DID (`docs/identity.md` → guest identity ladder).
class StoredRecoveryKey {
  StoredRecoveryKey({
    required this.did,
    required this.pubkeyHash,
    required this.pubkeyJwk,
    required this.guest,
    required this.createdAt,
  });

  final String did;

  /// SHA-256 hex of the canonical public JWK text.
  final String pubkeyHash;

  /// The ES256 public JWK (`{kty, crv, x, y}`).
  final Map<String, dynamic> pubkeyJwk;

  final bool guest;
  final DateTime createdAt;
}

/// One `identity_links` row: a verified Bluesky DID paired with a guest
/// device account. Rows are never deleted — re-pointing retires the old row.
class StoredIdentityLink {
  StoredIdentityLink({
    required this.blueskyDid,
    required this.guestDid,
    required this.verifiedVia,
    required this.createdAt,
    this.retiredAt,
  });

  final String blueskyDid;
  final String guestDid;

  /// How the link was verified, including `hosted_publisher` for storage.
  final String verifiedVia;
  final DateTime createdAt;
  final DateTime? retiredAt;

  bool get active => retiredAt == null;
}

/// The outcome of a link mutation ([AppViewStore.linkIdentity]).
class IdentityLinkResult {
  IdentityLinkResult({required this.ok, this.code});
  final bool ok;
  final String? code;
}

/// AppView SQLite store: persists guest recovery keys, encrypted guest PDS
/// credentials, and Bluesky ↔ guest identity links (plus hub tables managed
/// by `GameDirectory` on [db]).
class AppViewStore with CredentialStore, PolicyStore {
  AppViewStore._(this._db, this.policyDb, this.directoryDb);

  /// Opens (creating if needed) the database at [path] and ensures the
  /// schema. `:memory:` for tests.
  factory AppViewStore.open(
    String path, {
    String? policyPath,
    String? directoryPath,
  }) {
    final db = openSqliteDatabase(path);
    db.execute('PRAGMA busy_timeout = 5000;');
    try {
      db.execute('PRAGMA journal_mode = WAL;');
    } on SqliteException {
      // Another connection already set WAL; mode is persistent per DB file.
    }
    db.execute('''
      CREATE TABLE IF NOT EXISTS recovery_keys (
        did         TEXT PRIMARY KEY,
        pubkey_hash TEXT NOT NULL,
        pubkey_jwk  TEXT NOT NULL,
        guest       INTEGER NOT NULL DEFAULT 1,
        created_at  TEXT NOT NULL
      );
    ''');
    initializeCredentials(db);
    db.execute('''
      CREATE TABLE IF NOT EXISTS publisher_sessions (
        digest TEXT PRIMARY KEY, did TEXT NOT NULL, permissions TEXT NOT NULL,
        issued INTEGER NOT NULL, expires INTEGER NOT NULL, revoked INTEGER
      );
      CREATE INDEX IF NOT EXISTS publisher_expiry ON publisher_sessions(expires);
      CREATE TABLE IF NOT EXISTS revoked_player_sessions (
        digest TEXT PRIMARY KEY, expires_ms INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS revoked_player_expiry
        ON revoked_player_sessions (expires_ms);
      CREATE TABLE IF NOT EXISTS player_service_proofs (
        issuer TEXT NOT NULL,
        jti TEXT NOT NULL,
        expires_at INTEGER NOT NULL,
        PRIMARY KEY (issuer, jti)
      );
      CREATE INDEX IF NOT EXISTS player_service_proofs_expiry
        ON player_service_proofs (expires_at);
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS player_oauth_clients (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        collections TEXT NOT NULL
      );
    ''');
    const identityLinksSchema = """
      CREATE TABLE IF NOT EXISTS identity_links (
        id            INTEGER PRIMARY KEY AUTOINCREMENT,
        bluesky_did   TEXT NOT NULL,
        guest_did     TEXT NOT NULL,
        verified_via  TEXT NOT NULL
                      CHECK (verified_via IN ('device_key','oauth_relink','hosted_publisher')),
        created_at    TEXT NOT NULL,
        retired_at    TEXT
      );
    """;
    db.execute('BEGIN IMMEDIATE;');
    try {
      final schema =
          db
                  .select(
                    "SELECT sql FROM sqlite_master WHERE name = 'identity_links';",
                  )
                  .firstOrNull?['sql']
              as String?;
      if (schema != null && !schema.contains('hosted_publisher')) {
        db.execute(
          'ALTER TABLE identity_links RENAME TO prior_identity_links;',
        );
        db.execute(identityLinksSchema);
        db.execute(
          'INSERT INTO identity_links SELECT * FROM prior_identity_links;',
        );
        db.execute('DROP TABLE prior_identity_links;');
      } else {
        db.execute(identityLinksSchema);
      }
      db.execute("""
        CREATE UNIQUE INDEX IF NOT EXISTS identity_links_bluesky_active
        ON identity_links (bluesky_did)
        WHERE retired_at IS NULL AND verified_via <> 'hosted_publisher';
        CREATE UNIQUE INDEX IF NOT EXISTS identity_links_publisher_active
        ON identity_links (bluesky_did)
        WHERE retired_at IS NULL AND verified_via = 'hosted_publisher';
        CREATE UNIQUE INDEX IF NOT EXISTS identity_links_guest_active
        ON identity_links (guest_did) WHERE retired_at IS NULL;
      """);
      db.execute('COMMIT;');
    } catch (_) {
      db.execute('ROLLBACK;');
      db.dispose();
      rethrow;
    }
    db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS recovery_keys_pubkey_hash_unique'
      ' ON recovery_keys (pubkey_hash);',
    );
    final policy = policyPath == null ? db : openSqliteDatabase(policyPath);
    initializePolicy(policy);
    final directory = directoryPath == null
        ? db
        : openSqliteDatabase(directoryPath);
    directory.execute('''
      CREATE TABLE IF NOT EXISTS feed_curation (
        game_uri   TEXT PRIMARY KEY,
        boost      INTEGER NOT NULL DEFAULT 0,
        hidden     INTEGER NOT NULL DEFAULT 0,
        note       TEXT NOT NULL DEFAULT '',
        updated_at INTEGER NOT NULL
      );
    ''');
    for (final database in {policy, directory}) {
      database.execute('''
        CREATE TABLE IF NOT EXISTS operator_events (
          id INTEGER PRIMARY KEY, request_id TEXT UNIQUE NOT NULL, occurred INTEGER NOT NULL,
          actor TEXT NOT NULL, action TEXT NOT NULL, target TEXT NOT NULL,
          previous TEXT NOT NULL, current TEXT NOT NULL, outcome TEXT NOT NULL
        );
        CREATE TRIGGER IF NOT EXISTS immutable_operator_update BEFORE UPDATE ON operator_events
          BEGIN SELECT RAISE(ABORT, 'append only'); END;
        CREATE TRIGGER IF NOT EXISTS immutable_operator_delete BEFORE DELETE ON operator_events
          BEGIN SELECT RAISE(ABORT, 'append only'); END;
      ''');
    }
    return AppViewStore._(db, policy, directory);
  }

  final Database _db;
  @override
  final Database policyDb;
  final Database directoryDb;
  @override
  Database get db => _db;

  /// Use the database owning the row so that an audit failure rolls back the edit.
  T operatorChange<T>(
    String actor,
    String action,
    String target,
    T Function() change,
  ) {
    final kind = action.split('.').first;
    final database = kind == 'curation' ? directoryDb : policyDb;
    String snapshot() {
      final sql = switch (kind) {
        'curation' => 'SELECT boost,hidden FROM feed_curation WHERE game_uri=?',
        'realtime' => 'SELECT enabled FROM realtime_grants WHERE game_uri=?',
        'allow_did_web' =>
          'SELECT 1 AS approved FROM approved_did_web WHERE did=?',
        'game' || 'did' =>
          "SELECT 1 AS blocked FROM moderation_blocks WHERE target=? AND kind=?",
        _ => throw ArgumentError('Unknown operator action'),
      };
      return jsonEncode(
        database.select(sql, [
          target,
          if (kind == 'game' || kind == 'did') kind,
        ]).firstOrNull,
      );
    }

    if (target.length > 512) throw ArgumentError('Invalid target');
    database.execute('BEGIN IMMEDIATE');
    try {
      final previous = snapshot();
      final value = change();
      database.execute(
        "INSERT INTO operator_events(request_id,occurred,actor,action,target,previous,current,outcome) VALUES(lower(hex(randomblob(16))),?,?,?,?,?,?,'ok')",
        [
          DateTime.now().millisecondsSinceEpoch,
          actor,
          action,
          target,
          previous,
          snapshot(),
        ],
      );
      database.execute('COMMIT');
      return value;
    } catch (_) {
      database.execute('ROLLBACK');
      rethrow;
    }
  }

  Map<String, dynamic> issuePublisher(
    String did, {
    Set<String> permissions = const {'analytics', 'realtime', 'storage'},
  }) {
    final now = DateTime.now().toUtc();
    final expires = now.add(const Duration(days: 7));
    final random = Random.secure();
    final suffix = base64Url
        .encode(List.generate(32, (_) => random.nextInt(256)))
        .replaceAll('=', '');
    final token = 'pub_$suffix';
    db.execute('DELETE FROM publisher_sessions WHERE expires<=?', [
      now.millisecondsSinceEpoch,
    ]);
    db.execute('INSERT INTO publisher_sessions VALUES (?,?,?,?,?,NULL)', [
      hashSecret(token),
      did,
      jsonEncode(permissions.toList()),
      now.millisecondsSinceEpoch,
      expires.millisecondsSinceEpoch,
    ]);
    return {
      'status': 'ok',
      'did': did,
      'session': token,
      'expiresAt': expires.toIso8601String(),
    };
  }

  String? publisherFor(String? authorization, String permission) {
    if (authorization == null ||
        !RegExp(r'^Bearer pub_[a-zA-Z0-9_-]{43}$').hasMatch(authorization)) {
      return null;
    }
    final row = db.select(
      'SELECT did, permissions FROM publisher_sessions WHERE digest=? AND revoked IS NULL AND expires>?',
      [
        hashSecret(authorization.substring(7)),
        DateTime.now().millisecondsSinceEpoch,
      ],
    ).firstOrNull;
    if (row == null ||
        !(jsonDecode(row['permissions'] as String) as List).contains(
          permission,
        )) {
      return null;
    }
    return row['did'] as String;
  }

  void revokePublisher(String authorization) {
    db.execute(
      'UPDATE publisher_sessions SET revoked=? WHERE digest=? AND revoked IS NULL',
      [
        DateTime.now().millisecondsSinceEpoch,
        hashSecret(authorization.substring(7)),
      ],
    );
  }

  void savePlayerOAuthClient(String id, String name, List<String> collections) {
    _db.execute('INSERT OR IGNORE INTO player_oauth_clients VALUES (?, ?, ?)', [
      id,
      name,
      jsonEncode(collections),
    ]);
  }

  ({String name, List<String> collections})? playerOAuthClient(String id) {
    final row = _db.select(
      'SELECT name, collections FROM player_oauth_clients WHERE id = ?',
      [id],
    ).firstOrNull;
    if (row == null) return null;
    return (
      name: row['name'] as String,
      collections: (jsonDecode(row['collections'] as String) as List)
          .cast<String>(),
    );
  }

  // Only authenticated sessions are recorded. Never persist the bearer itself.
  void revokePlayerSession(String token, int expiresMs, DateTime now) {
    _db.execute('DELETE FROM revoked_player_sessions WHERE expires_ms <= ?', [
      now.millisecondsSinceEpoch,
    ]);
    _db.execute('INSERT OR IGNORE INTO revoked_player_sessions VALUES (?, ?)', [
      hashSecret(token),
      expiresMs,
    ]);
  }

  bool playerSessionRevoked(String token) => _db.select(
    'SELECT 1 FROM revoked_player_sessions WHERE digest = ?',
    [hashSecret(token)],
  ).isNotEmpty;

  bool consumePlayerServiceProof(String did, String jti, int expiry, int now) {
    _db.execute('DELETE FROM player_service_proofs WHERE expires_at <= ?', [
      now,
    ]);
    _db.execute(
      'INSERT OR IGNORE INTO player_service_proofs VALUES (?, ?, ?)',
      [did, jti, expiry],
    );
    return _db.updatedRows == 1;
  }

  void close() {
    if (!identical(_db, policyDb)) policyDb.dispose();
    if (!identical(_db, directoryDb)) directoryDb.dispose();
    _db.dispose();
  }

  // ---- Guest credentials --------------------------------------------------

  String? didForRecoveryKey(String pubkeyHash) {
    final rows = _db.select(
      'SELECT did FROM recovery_keys WHERE pubkey_hash = ? LIMIT 1;',
      [pubkeyHash],
    );
    return rows.isEmpty ? null : rows.first['did'] as String;
  }

  // ---- Identity links (Bluesky <-> guest) ---------------------------------

  IdentityLinkResult linkIdentity({
    required String blueskyDid,
    required String guestDid,
    required String via,
  }) {
    if (via != 'device_key') {
      return IdentityLinkResult(ok: false, code: 'invalid_via');
    }
    _db.execute('BEGIN IMMEDIATE;');
    try {
      final hasKey = _db.select(
        'SELECT 1 FROM recovery_keys WHERE did = ? AND guest = 1 LIMIT 1;',
        [guestDid],
      );
      final hasCred = _db.select(
        'SELECT 1 FROM guest_credentials WHERE did = ? LIMIT 1;',
        [guestDid],
      );
      if (hasKey.isEmpty || hasCred.isEmpty) {
        _db.execute('ROLLBACK;');
        return IdentityLinkResult(ok: false, code: 'not_guest');
      }
      _db.execute(
        'UPDATE identity_links SET retired_at = ?'
        " WHERE retired_at IS NULL AND verified_via <> 'hosted_publisher'"
        ' AND (bluesky_did = ? OR guest_did = ?);',
        [DateTime.now().toUtc().toIso8601String(), blueskyDid, guestDid],
      );
      try {
        _db.execute(
          'INSERT INTO identity_links'
          ' (bluesky_did, guest_did, verified_via, created_at)'
          ' VALUES (?, ?, ?, ?);',
          [blueskyDid, guestDid, via, DateTime.now().toUtc().toIso8601String()],
        );
      } on SqliteException catch (error) {
        if (error.message.contains('UNIQUE')) {
          _db.execute('ROLLBACK;');
          return IdentityLinkResult(ok: false, code: 'conflict');
        }
        rethrow;
      }
      _db.execute('COMMIT;');
      return IdentityLinkResult(ok: true);
    } catch (_) {
      _db.execute('ROLLBACK;');
      rethrow;
    }
  }

  int identityLinkHistoryCount() =>
      _db.select('SELECT COUNT(*) c FROM identity_links').first['c'] as int;

  int historyRowsWhereActive() =>
      _db
              .select(
                'SELECT COUNT(*) c FROM identity_links WHERE retired_at IS NULL',
              )
              .first['c']
          as int;

  StoredIdentityLink? identityLinkFor(
    String blueskyDid, {
    bool hostedPublisher = false,
  }) => _identityLink(
    hostedPublisher
        ? "bluesky_did = ? AND verified_via = 'hosted_publisher'"
        : "bluesky_did = ? AND verified_via <> 'hosted_publisher'",
    [blueskyDid],
  );

  StoredIdentityLink? identityLinkOfGuest(String guestDid) => _identityLink(
    "guest_did = ? AND verified_via <> 'hosted_publisher'",
    [guestDid],
  );

  /// Persists a dedicated storage account and its link together.
  String bindHostedPublisher(
    String blueskyDid,
    StoredGuestCredential credential,
  ) {
    _db.execute('BEGIN IMMEDIATE;');
    try {
      final existing = identityLinkFor(blueskyDid, hostedPublisher: true);
      if (existing == null) {
        upsertGuestCredential(credential);
        _db.execute(
          'INSERT INTO identity_links'
          " (bluesky_did, guest_did, verified_via, created_at)"
          " VALUES (?, ?, 'hosted_publisher', ?);",
          [
            blueskyDid,
            credential.did,
            credential.createdAt.toUtc().toIso8601String(),
          ],
        );
      }
      _db.execute('COMMIT;');
      return existing?.guestDid ?? credential.did;
    } catch (_) {
      _db.execute('ROLLBACK;');
      rethrow;
    }
  }

  StoredIdentityLink? _identityLink(String where, List<Object?> args) {
    final rows = _db.select(
      'SELECT bluesky_did, guest_did, verified_via, created_at, retired_at'
      ' FROM identity_links WHERE retired_at IS NULL AND $where LIMIT 1;',
      args,
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    return StoredIdentityLink(
      blueskyDid: row['bluesky_did'] as String,
      guestDid: row['guest_did'] as String,
      verifiedVia: row['verified_via'] as String,
      createdAt: DateTime.parse(row['created_at'] as String),
      retiredAt: row['retired_at'] is String
          ? DateTime.parse(row['retired_at'] as String)
          : null,
    );
  }

  // ---- Feed curation (boost / pin / soft-hide) ----------------------------

  void setFeedCuration({
    required String gameUri,
    int boost = 0,
    bool hidden = false,
    String note = '',
  }) {
    directoryDb.execute(
      'INSERT INTO feed_curation (game_uri, boost, hidden, note, updated_at)'
      ' VALUES (?, ?, ?, ?, ?)'
      ' ON CONFLICT(game_uri) DO UPDATE SET'
      ' boost = excluded.boost, hidden = excluded.hidden,'
      ' note = excluded.note, updated_at = excluded.updated_at;',
      [
        gameUri,
        boost,
        hidden ? 1 : 0,
        note,
        DateTime.now().millisecondsSinceEpoch ~/ 1000,
      ],
    );
  }

  void removeFeedCuration(String gameUri) {
    directoryDb.execute('DELETE FROM feed_curation WHERE game_uri = ?;', [
      gameUri,
    ]);
  }

  List<Map<String, dynamic>> listFeedCuration() => [
    for (final row in directoryDb.select(
      'SELECT game_uri, boost, hidden, note, updated_at FROM feed_curation'
      ' ORDER BY boost DESC, updated_at DESC;',
    ))
      {
        'gameUri': row['game_uri'] as String,
        'boost': row['boost'] as int,
        'hidden': (row['hidden'] as int) != 0,
        'note': row['note'] as String,
        'updatedAt': row['updated_at'] as int,
      },
  ];

  // ---- Recovery keys ------------------------------------------------------

  void addRecoveryKey(StoredRecoveryKey key) {
    final existing = _db.select('SELECT 1 FROM recovery_keys WHERE did = ?;', [
      key.did,
    ]);
    if (existing.isNotEmpty) {
      throw StateError('a recovery key already exists for ${key.did}');
    }
    try {
      _db.execute(
        'INSERT INTO recovery_keys (did, pubkey_hash, pubkey_jwk, guest,'
        ' created_at) VALUES (?, ?, ?, ?, ?);',
        [
          key.did,
          key.pubkeyHash,
          jsonEncode(key.pubkeyJwk),
          key.guest ? 1 : 0,
          key.createdAt.toUtc().toIso8601String(),
        ],
      );
    } on SqliteException catch (_) {
      throw StateError('a recovery key already exists for ${key.did}');
    }
  }

  StoredRecoveryKey? recoveryKeyFor(String did) {
    final rows = _db.select(
      'SELECT did, pubkey_hash, pubkey_jwk, guest, created_at'
      ' FROM recovery_keys WHERE did = ?;',
      [did],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    return StoredRecoveryKey(
      did: row['did'] as String,
      pubkeyHash: row['pubkey_hash'] as String,
      pubkeyJwk:
          jsonDecode(row['pubkey_jwk'] as String) as Map<String, dynamic>,
      guest: (row['guest'] as int) == 1,
      createdAt: DateTime.parse(row['created_at'] as String),
    );
  }
}
