import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

import '../context.dart';

final class SettingsStore {
  SettingsStore(this.db);
  final Database db;

  String? _read(String key) =>
      db.select('SELECT value FROM settings WHERE name=?', [
            key,
          ]).firstOrNull?['value']
          as String?;

  void _save(String key, String value) =>
      db.execute('INSERT OR REPLACE INTO settings VALUES(?,?)', [key, value]);

  String? account(String owner, Uri pds) =>
      _read('upload-account/$owner/${pds.origin}');
  void rememberAccount(String owner, Uri pds, String did) =>
      _save('upload-account/$owner/${pds.origin}', did);

  String? get hostedSession => _read('hosted_session');
  set hostedSession(String encrypted) => _save('hosted_session', encrypted);

  void forgetBuildAccounts() => db.execute(
    "DELETE FROM settings WHERE name='hosted_session' OR name LIKE 'upload-account/%'",
  );

  void bind(Context context) {
    final bound = _read('installation');
    final origins = [context.publisher.origin, context.gateway.origin];
    final binding = jsonEncode({
      ...context.origins.map((key, value) => MapEntry(key, value.origin)),
      'appview': context.appview.origin,
    });
    if (bound != null) {
      final saved = jsonDecode(bound);
      // Earlier clients bound the context to a third, retired account field.
      final legacy =
          saved is List &&
          saved.length == 3 &&
          saved[0] == origins[0] &&
          saved[1] == origins[1];
      final matching =
          saved is Map &&
          saved['publisher'] == origins[0] &&
          saved['gateway'] == origins[1] &&
          saved['appview'] == context.appview.origin;
      if (!legacy && !matching) {
        throw StateError(
          'The saved installation endpoints have changed. Run devolve set-host URL again.',
        );
      }
    }
    _save('installation', binding);
  }
}
