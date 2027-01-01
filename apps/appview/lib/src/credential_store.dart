import 'package:sqlite3/sqlite3.dart';

/// One `guest_credentials` row: the encrypted PDS password and refresh token
/// for a device-account DID (`docs/identity.md` → guest identity ladder).
class StoredGuestCredential {
  StoredGuestCredential({
    required this.did,
    required this.handle,
    required this.password,
    required this.createdAt,
    this.refreshToken = '',
  });

  final String did;
  final String handle;

  /// The generated app password, encrypted at rest ([CredentialCipher]).
  final String password;

  /// The PDS refresh JWT from account creation or the last re-issue,
  /// encrypted at rest like the password; empty when none is held.
  final String refreshToken;

  final DateTime createdAt;
}

void initializeCredentials(Database db) {
  db.execute('''
      CREATE TABLE IF NOT EXISTS guest_credentials (
        did           TEXT PRIMARY KEY,
        handle        TEXT NOT NULL,
        password      TEXT NOT NULL,
        refresh_token TEXT NOT NULL DEFAULT '',
        created_at    TEXT NOT NULL
      );
    ''');
  final guestColumns = {
    for (final row in db.select('PRAGMA table_info(guest_credentials);'))
      row['name'] as String,
  };
  if (!guestColumns.contains('refresh_token')) {
    db.execute(
      "ALTER TABLE guest_credentials ADD COLUMN refresh_token TEXT NOT NULL DEFAULT '';",
    );
  }
}

mixin CredentialStore {
  Database get db;
  void upsertGuestCredential(StoredGuestCredential credential) {
    db.execute(
      'INSERT INTO guest_credentials (did, handle, password, refresh_token,'
      ' created_at) VALUES (?, ?, ?, ?, ?)'
      ' ON CONFLICT(did) DO UPDATE SET handle = excluded.handle,'
      ' password = excluded.password,'
      ' refresh_token = excluded.refresh_token,'
      ' created_at = excluded.created_at;',
      [
        credential.did,
        credential.handle,
        credential.password,
        credential.refreshToken,
        credential.createdAt.toUtc().toIso8601String(),
      ],
    );
  }

  StoredGuestCredential? guestCredentialFor(String did) {
    final rows = db.select(
      'SELECT did, handle, password, refresh_token, created_at'
      ' FROM guest_credentials WHERE did = ?;',
      [did],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    return StoredGuestCredential(
      did: row['did'] as String,
      handle: row['handle'] as String,
      password: row['password'] as String,
      refreshToken: row['refresh_token'] as String? ?? '',
      createdAt: DateTime.parse(row['created_at'] as String),
    );
  }
}
