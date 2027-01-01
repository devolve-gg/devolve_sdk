import 'dart:io';

import 'package:devolve_credentials/devolve_credentials.dart';
import 'package:path/path.dart' as path;
import 'package:sqlite3/sqlite3.dart';

import '../context.dart';
import '../failure.dart';
import 'draft_store.dart';
import 'migrations.dart';
import 'project_store.dart';
import 'release_store.dart';
import 'settings_store.dart';

class CliState {
  CliState(this.db, this.lock, this.credentials, this.vault);
  final CredentialVault vault;
  final Database db, lock;
  late final settings = SettingsStore(db);
  late final projects = ProjectStore(db);
  late final drafts = DraftStore(db);
  late final releases = ReleaseStore(db);
  final File credentials;

  static Directory directory(Context context) =>
      Directory(path.join(context.home, 'state'));

  static File sessionFile(Context context) =>
      File(path.join(directory(context).path, '${context.name}.session.json'));

  static CredentialVault credentialVault(Context context) =>
      CredentialVault(directory(context), 'Devolve Publisher');

  static Future<void> checkDirectory(Directory dir) async {
    if (await FileSystemEntity.type(dir.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        (!Platform.isWindows && ((await dir.stat()).mode & 0x3f) != 0)) {
      throw StateError('Restrict ${dir.path} to your account (chmod 700).');
    }
  }

  static Future<CliState> open(
    Context context, {
    CredentialVault? vault,
  }) async {
    final dir = directory(context);
    if (!await dir.exists()) {
      await dir.parent.create(recursive: true);
      if (Platform.isWindows) {
        await dir.create();
      } else {
        final creation = await Process.run('mkdir', ['-m', '700', dir.path]);
        if (creation.exitCode != 0 && !await dir.exists())
          throw StateError('Could not create CLI state at ${dir.path}.');
      }
    }
    await checkDirectory(dir);
    String stateFile(String extension) =>
        path.join(dir.path, '${context.name}.$extension');
    final lock = sqlite3.open(stateFile('lock.sqlite'));
    Database? state;
    try {
      lock.execute('PRAGMA busy_timeout=300; BEGIN IMMEDIATE');
      final db = state = sqlite3.open(stateFile('sqlite'));
      migrate(db);
      SettingsStore(db).bind(context);
      return CliState(
        db,
        lock,
        sessionFile(context),
        vault ?? credentialVault(context),
      );
    } catch (error) {
      state?.dispose();
      lock.dispose();
      if (error is SqliteException && error.resultCode == 5) {
        throw const CliFailure(
          'busy',
          'Another CLI command is using this host.',
        );
      }
      rethrow;
    }
  }

  void close() {
    db.dispose();
    lock.dispose();
  }
}
