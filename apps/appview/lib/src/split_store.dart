import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import 'appview_store.dart';
import 'authority_service.dart';
import 'authority_store.dart';
import 'ident/credential_cipher.dart';
import 'hub/directory.dart';
import 'policy_store.dart';
import 'node_environment.dart';
import 'sqlite_database.dart';

/// Offline migration. A successful directory rename publishes the four stores.
/// The original (including any committed WAL) remains available for rollback.
void splitStore(String sourcePath, String outputPath, Map<String, String> env) {
  final output = Directory(outputPath);
  if (!File(sourcePath).existsSync() ||
      FileSystemEntity.typeSync(outputPath, followLinks: false) !=
          FileSystemEntityType.notFound) {
    throw const FormatException(
      'Supply an existing rooms.db and a new output directory.',
    );
  }
  final staging = output.parent.createTempSync('.split-store-');
  try {
    final appPath = '${staging.path}/appview/identity.db';
    final authPath = '${staging.path}/authority/authority.db';
    File(appPath).parent.createSync();
    File(authPath).parent.createSync();
    final source = openSqliteDatabase(sourcePath, mode: OpenMode.readOnly);
    try {
      if (source
          .select(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='guest_credentials'",
          )
          .isEmpty) {
        throw const FormatException('Expected a Devolve identity database.');
      }
      source.execute('VACUUM INTO ?', [appPath]);
    } finally {
      source.dispose();
    }
    final app = AppViewStore.open(appPath);
    try {
      final auth = AuthorityStore.open(authPath);
      try {
        final hasAuthorities = app.db
            .select(
              "SELECT 1 FROM sqlite_master WHERE type='table' AND name='game_authorities'",
            )
            .isNotEmpty;
        if (hasAuthorities) {
          final rows = app.db.select(
            'SELECT scope, did, created_at FROM game_authorities',
          );
          if (rows.isNotEmpty) {
            final secrets = loadAuthorityEnvironment(env);
            final old = CredentialCipher.fromEnvironment(environment: secrets);
            final next = authorityCipher(secrets);
            for (final row in rows) {
              final did = row['did'] as String;
              final cred = app.guestCredentialFor(did);
              if (cred == null ||
                  app.recoveryKeyFor(did) != null ||
                  app.db.select(
                    'SELECT 1 FROM identity_links WHERE guest_did = ? OR bluesky_did = ?',
                    [did, did],
                  ).isNotEmpty) {
                throw FormatException('Missing or shared credential for $did.');
              }
              String rekey(String value, String purpose) => next.encrypt(
                did,
                old.decrypt(did, value, purpose: purpose),
                purpose: purpose,
              );
              auth.bindGameAuthority(
                scope: row['scope'] as String,
                did: did,
                credential: StoredGuestCredential(
                  did: did,
                  handle: cred.handle,
                  createdAt: cred.createdAt,
                  password: rekey(cred.password, 'password'),
                  refreshToken: cred.refreshToken.isEmpty
                      ? ''
                      : rekey(cred.refreshToken, 'refresh_token'),
                ),
              );
              auth.db.execute(
                'UPDATE game_authorities SET created_at = ? WHERE did = ?',
                [row['created_at'], did],
              );
            }
          }
          app.db.execute(
            'DELETE FROM guest_credentials WHERE did IN (SELECT did FROM game_authorities)',
          );
          app.db.execute('DROP TABLE game_authorities');
        }
        final policyDir = Directory('${staging.path}/policy')..createSync();
        final policy = openSqliteDatabase('${policyDir.path}/policy.db');
        try {
          initializePolicy(policy);
        } finally {
          policy.dispose();
        }
        final directory = openSqliteDatabase(
          '${staging.path}/appview/directory.db',
        );
        try {
          GameDirectory(directory);
        } finally {
          directory.dispose();
        }
        app.db.execute('ATTACH DATABASE ? AS policy', [
          '${policyDir.path}/policy.db',
        ]);
        app.db.execute('ATTACH DATABASE ? AS directory', [
          '${staging.path}/appview/directory.db',
        ]);
        for (final table in [
          'moderation_blocks',
          'approved_did_web',
          'hub_games',
          'hub_game_tags',
          'hub_activity',
          'hub_firehose',
          'hub_sessions',
          'feed_curation',
        ]) {
          final target =
              (table == 'moderation_blocks' || table == 'approved_did_web')
              ? 'policy'
              : 'directory';
          if (app.db.select(
            "SELECT 1 FROM main.sqlite_master WHERE type = 'table' AND name = ?",
            [table],
          ).isEmpty) {
            continue;
          }
          final columns = app.db
              .select('PRAGMA main.table_info($table)')
              .map((r) => '"${(r['name'] as String).replaceAll('"', '""')}"')
              .join(',');
          app.db.execute(
            'INSERT INTO $target.$table ($columns) SELECT $columns FROM main.$table',
          );
          if (table == 'hub_games' || table == 'hub_activity') {
            app.db.execute(
              'DELETE FROM directory.sqlite_sequence WHERE name = ?',
              [table],
            );
            app.db.execute(
              'INSERT INTO directory.sqlite_sequence SELECT * FROM main.sqlite_sequence WHERE name = ?',
              [table],
            );
          }
          app.db.execute('DROP TABLE main.$table');
        }
        app.db.execute('DROP TABLE main.policy_revision');
        app.db.execute('DETACH DATABASE policy');
        app.db.execute('DETACH DATABASE directory');
        app.db.execute('VACUUM');
      } finally {
        auth.close();
      }
    } finally {
      app.close();
    }
    staging.renameSync(output.absolute.path);
  } finally {
    if (staging.existsSync()) staging.deleteSync(recursive: true);
  }
}
