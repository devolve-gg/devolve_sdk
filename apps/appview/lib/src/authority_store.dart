import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

import 'credential_store.dart';
import 'sqlite_database.dart';

class AuthorityStore with CredentialStore {
  AuthorityStore._(this.db);

  factory AuthorityStore.open(String path) {
    final db = openSqliteDatabase(path);
    db.execute('PRAGMA busy_timeout = 5000;');
    db.execute('PRAGMA journal_mode = WAL;');
    initializeCredentials(db);
    db.execute('''
      CREATE TABLE IF NOT EXISTS game_authorities (
        scope      TEXT PRIMARY KEY,
        did        TEXT NOT NULL UNIQUE,
        created_at TEXT NOT NULL
      );
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS worker_secrets (
        scope TEXT NOT NULL, name TEXT NOT NULL, sealed TEXT NOT NULL,
        updated_at TEXT NOT NULL, PRIMARY KEY(scope,name)
      );
      CREATE TABLE IF NOT EXISTS worker_http_usage (
        scope TEXT PRIMARY KEY, minute INTEGER NOT NULL, calls INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS worker_secret_usage (
        scope TEXT NOT NULL, name TEXT NOT NULL, day INTEGER NOT NULL,
        calls INTEGER NOT NULL, PRIMARY KEY(scope,name)
      );
      CREATE TABLE IF NOT EXISTS world_checkpoints (
        scope      TEXT NOT NULL,
        world_key  TEXT NOT NULL,
        data       BLOB NOT NULL,
        is_binary  INTEGER NOT NULL DEFAULT 1,
        updated_at TEXT NOT NULL,
        PRIMARY KEY(scope, world_key)
      );
    ''');
    return AuthorityStore._(db);
  }

  @override
  final Database db;

  void close() => db.dispose();

  // ---- Game authorities ---------------------------------------------------

  String? authorityDidForScope(String scope) {
    final rows = db.select(
      'SELECT did FROM game_authorities WHERE scope = ? LIMIT 1;',
      [scope],
    );
    return rows.isEmpty ? null : rows.first['did'] as String;
  }

  /// Atomically stores a game authority DID and its encrypted PDS credential.
  /// Returns the bound DID (preserving any existing binding on a race).
  String bindGameAuthority({
    required String scope,
    required String did,
    required StoredGuestCredential credential,
  }) {
    db.execute('BEGIN IMMEDIATE;');
    try {
      final existing = db.select(
        'SELECT did FROM game_authorities WHERE scope = ? LIMIT 1;',
        [scope],
      );
      if (existing.isNotEmpty) {
        db.execute('COMMIT;');
        return existing.first['did'] as String;
      }
      upsertGuestCredential(credential);
      db.execute(
        'INSERT INTO game_authorities (scope, did, created_at)'
        ' VALUES (?, ?, ?);',
        [scope, did, credential.createdAt.toUtc().toIso8601String()],
      );
      db.execute('COMMIT;');
      return did;
    } catch (_) {
      db.execute('ROLLBACK;');
      rethrow;
    }
  }

  // ---- Private Wasm world checkpoints -------------------------------------

  ({Uint8List bytes, bool isBinary})? loadWorldCheckpoint(
    String scope,
    String worldKey,
  ) {
    final rows = db.select(
      'SELECT data, is_binary FROM world_checkpoints'
      ' WHERE scope = ? AND world_key = ? LIMIT 1;',
      [scope, worldKey],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    final raw = row['data'];
    final bytes = raw is Uint8List
        ? raw
        : Uint8List.fromList((raw as List).cast<int>());
    final isBinary = (row['is_binary'] as int? ?? 1) != 0;
    return (bytes: bytes, isBinary: isBinary);
  }

  void saveWorldCheckpoint({
    required String scope,
    required String worldKey,
    required Uint8List bytes,
    required bool isBinary,
  }) {
    db.execute(
      'INSERT INTO world_checkpoints (scope, world_key, data, is_binary, updated_at)'
      ' VALUES (?, ?, ?, ?, ?)'
      ' ON CONFLICT(scope, world_key) DO UPDATE SET'
      '   data = excluded.data,'
      '   is_binary = excluded.is_binary,'
      '   updated_at = excluded.updated_at;',
      [
        scope,
        worldKey,
        bytes,
        isBinary ? 1 : 0,
        DateTime.now().toUtc().toIso8601String(),
      ],
    );
  }
}
