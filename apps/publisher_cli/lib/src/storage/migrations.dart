import 'package:sqlite3/sqlite3.dart';

/// Only run migrations while holding the installation lock.
void migrate(Database db) {
  if (db.userVersion > 5) {
    throw StateError('This state was written by a newer version of devolve.');
  }
  db.execute('''
        PRAGMA secure_delete=ON;
        CREATE TABLE IF NOT EXISTS settings(name TEXT PRIMARY KEY,value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS projects(owner TEXT,folder TEXT,game TEXT,PRIMARY KEY(owner,folder));
      ''');
  if (db.userVersion == 0) {
    // Release keys are content hashes. Identical builds in different repos
    // have different AT URIs and both previews must remain publishable.
    final columns = db.select('PRAGMA table_info(previews)');
    db.execute('BEGIN IMMEDIATE');
    try {
      if (columns.isNotEmpty) {
        db.execute('ALTER TABLE previews RENAME TO old_previews');
      }
      db.execute(
        'CREATE TABLE previews(owner TEXT,game TEXT,release TEXT,cid TEXT,previous TEXT,build_did TEXT NOT NULL,hosted_pds TEXT,folder TEXT,UNIQUE(owner,game,release,build_did))',
      );
      if (columns.isNotEmpty) {
        final did = columns.any((c) => c['name'] == 'build_did')
            ? 'COALESCE(build_did,owner)'
            : 'owner';
        db.execute(
          'INSERT INTO previews(rowid,owner,game,release,cid,previous,build_did) SELECT rowid,owner,game,release,cid,previous,$did FROM old_previews',
        );
        db.execute('DROP TABLE old_previews');
      }
      db.userVersion = 2;
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  } else if (db.userVersion == 1) {
    final columns = db.select('PRAGMA table_info(previews)');
    if (!columns.any((c) => c['name'] == 'folder')) {
      db.execute('ALTER TABLE previews ADD COLUMN folder TEXT');
    }
    db.userVersion = 2;
  }
  if (db.userVersion == 2) {
    db.execute('''
          BEGIN IMMEDIATE;
          ALTER TABLE previews ADD COLUMN capture_id TEXT;
          PRAGMA user_version = 3;
          COMMIT;
        ''');
  }
  if (db.userVersion == 3) {
    // One release can be reviewed with multiple different listings. Keep
    // pre-upgrade rows for status, but never infer a listing from a path.
    db.execute('''
          BEGIN IMMEDIATE;
          ALTER TABLE previews RENAME TO previews_v3;
          CREATE TABLE previews(
            owner TEXT, game TEXT, release TEXT, cid TEXT, previous TEXT,
            build_did TEXT NOT NULL, hosted_pds TEXT, folder TEXT, capture_id TEXT,
            draft_id TEXT UNIQUE, snapshot TEXT
          );
          INSERT INTO previews(rowid,owner,game,release,cid,previous,build_did,hosted_pds,folder,capture_id)
            SELECT rowid,owner,game,release,cid,previous,build_did,hosted_pds,folder,capture_id FROM previews_v3;
          DROP TABLE previews_v3;
          CREATE INDEX previews_by_release ON previews(owner,release);
          CREATE TABLE IF NOT EXISTS preview_assets(cid TEXT PRIMARY KEY, bytes BLOB NOT NULL);
          PRAGMA user_version = 4;
          COMMIT;
        ''');
  }
  if (db.userVersion == 4) {
    // A preview alone is never evidence that a release was published.
    db.execute('''
      BEGIN IMMEDIATE;
      CREATE TABLE IF NOT EXISTS publications(
        owner TEXT NOT NULL, game TEXT NOT NULL, listing_cid TEXT NOT NULL,
        build_uri TEXT NOT NULL, build_cid TEXT NOT NULL, version TEXT,
        observed TEXT NOT NULL, checksum TEXT NOT NULL,
        PRIMARY KEY(owner,game,listing_cid)
      );
      PRAGMA user_version = 5;
      COMMIT;
    ''');
  }
}
