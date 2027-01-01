import 'package:sqlite3/sqlite3.dart';

/// A project remembers which listing a build folder last targeted.
final class ProjectStore {
  ProjectStore(this.db);
  final Database db;

  String? gameFor(String owner, String folder) =>
      db.select('SELECT game FROM projects WHERE owner=? AND folder=?', [
            owner,
            folder,
          ]).firstOrNull?['game']
          as String?;

  void remember(String owner, String folder, String game) => db.execute(
    'INSERT OR REPLACE INTO projects VALUES(?,?,?)',
    [owner, folder, game],
  );
}
