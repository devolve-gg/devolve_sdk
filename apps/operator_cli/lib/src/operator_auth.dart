import 'dart:io';
import 'dart:math';

import 'package:devolve_credentials/devolve_credentials.dart';
import 'package:devolve_oauth/devolve_oauth.dart' show OAuthLoopback;
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;
import 'package:sqlite3/sqlite3.dart';

import 'operator_context.dart';

class OperatorAuth {
  OperatorAuth(this.context, this.client, {CredentialVault? vault})
    : vault =
          vault ?? CredentialVault(context.stateDirectory, 'Devolve Operator');
  final CredentialVault vault;
  String get _purpose => 'session/${context.name}/${context.node.origin}';

  final OperatorContext context;
  final http.Client client;
  Future<Json> login(String handle, Future<void> Function(Uri) open) async {
    final node = context.node;
    final random = Random.secure();
    final verifier = List.generate(
      32,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    String? flow;
    final callback = await OAuthLoopback.open(
      applicationName: 'Devolve Operator CLI',
      accept: (uri) async =>
          flow != null &&
          uri.queryParameters['state'] == flow &&
          uri.queryParameters['iss'] == node.origin,
    );
    try {
      final start = await readJson(
        client,
        node
            .resolve('/auth/operator/start')
            .replace(
              queryParameters: {
                'handle': handle.replaceFirst(RegExp(r'^@'), ''),
                'format': 'json',
                'port': callback.redirectUri.port.toString(),
                'handoff': hashSecret(verifier),
              },
            ),
      );
      final id = start?['flow'];
      if (id is! String || !RegExp(r'^[A-Za-z0-9_-]{24}$').hasMatch(id)) {
        throw const PublishingException('Invalid operator sign-in flow.');
      }
      flow = id;
      final browser = node
          .resolve('/auth/continue')
          .replace(queryParameters: {'flow': id});
      if (start?['authorizationUrl'] != browser.toString()) {
        throw const PublishingException(
          'Sign-in URL does not match the configured AppView.',
        );
      }
      await open(browser);
      final redirect = await callback.callback.timeout(
        const Duration(minutes: 5),
      );
      final code = redirect.queryParameters['code'];
      if (code == null || !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(code)) {
        throw const PublishingException('Operator sign-in did not complete.');
      }
      final reply = await response(
        client,
        request(
          'GET',
          node.resolve('/auth/result?flow=$id'),
          headers: {
            'authorization': 'Bearer $verifier',
            'X-Devolve-Operator-Code': code,
          },
        ),
      );
      if (reply.statusCode == 403) {
        throw const PublishingException(
          'Operator login denied. Check the AppView adminDids allowlist.',
        );
      }
      final result = decode(reply);
      final token = result?['session'];
      final did = result?['did'];
      final expires = result?['expiresAt'];
      if (reply.statusCode != 200 ||
          token is! String ||
          !RegExp(r'^op_[A-Za-z0-9_-]{43}$').hasMatch(token) ||
          did is! String ||
          expires is! String ||
          DateTime.tryParse(expires)?.isAfter(DateTime.now()) != true) {
        throw const PublishingException(
          'AppView did not issue an operator session.',
        );
      }
      await _withDb((db) async {
        final encrypted = await vault.seal(_purpose, token);
        db.execute('INSERT OR REPLACE INTO sessions VALUES (?, ?, ?, ?)', [
          context.name,
          node.origin,
          encrypted,
          expires,
        ]);
      });
      return {'did': did, 'expiresAt': expires};
    } finally {
      await callback.close();
    }
  }

  Future<T> _withDb<T>(Future<T> Function(Database) action) async {
    final dir = context.stateDirectory;
    if (!await dir.exists()) {
      await dir.parent.create(recursive: true);
      if (Platform.isWindows) {
        await dir.create();
      } else {
        final creation = await Process.run('mkdir', ['-m', '700', dir.path]);
        if (creation.exitCode != 0 && !await dir.exists()) {
          throw const PublishingException(
            'Could not create the operator session directory.',
          );
        }
      }
    }
    if (await FileSystemEntity.type(dir.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        (!Platform.isWindows && ((await dir.stat()).mode & 0x3f) != 0)) {
      throw PublishingException(
        'Restrict ${dir.path} to your account (chmod 700).',
      );
    }
    final db = sqlite3.open(path.join(dir.path, 'sessions.sqlite'));
    try {
      db.execute('PRAGMA busy_timeout=3000; PRAGMA secure_delete=ON');
      db.execute(
        'CREATE TABLE IF NOT EXISTS sessions(context TEXT, origin TEXT, token TEXT, expires TEXT, PRIMARY KEY(context, origin))',
      );
      return await action(db);
    } finally {
      db.dispose();
    }
  }

  Future<String?> _storedToken({String? forgetToken, bool logout = false}) =>
      _withDb((db) async {
        final row = db.select(
          'SELECT token, expires FROM sessions WHERE context=? AND origin=?',
          [context.name, context.node.origin],
        ).firstOrNull;
        if (row == null) return null;
        if (!DateTime.parse(row['expires'] as String).isAfter(DateTime.now())) {
          db.execute('DELETE FROM sessions WHERE token=?', [row['token']]);
          return null;
        }
        final saved = row['token'] as String;
        // Remove the exact saved grant before any remote call. A concurrent
        // login with another grant must survive even if this logout fails.
        void remove() {
          db.execute(
            'DELETE FROM sessions WHERE context=? AND origin=? AND token=?',
            [context.name, context.node.origin, saved],
          );
        }

        if (logout) remove();
        final token = await vault.open(_purpose, saved);
        if (forgetToken == token) remove();
        return token;
      });

  Future<String> currentToken() async =>
      await _storedToken() ??
      (throw const PublishingException(
        'Sign in with devolve-operator login <handle> --context NAME.',
      ));

  Future<void> forget(String token) async {
    await _storedToken(forgetToken: token);
  }

  Future<Json> logout() async {
    final token = await _storedToken(logout: true);
    if (token != null) {
      final http.Response reply;
      try {
        reply = await response(
          client,
          request(
            'DELETE',
            context.node.resolve('/operator/session'),
            headers: {'authorization': 'Bearer $token'},
          ),
        );
      } catch (_) {
        throw const PublishingException(
          'Local session cleared. Could not confirm remote operator logout.',
        );
      }
      if (reply.statusCode != 200 && reply.statusCode != 401) {
        throw PublishingException(
          'Local session cleared. AppView could not revoke the operator session (HTTP ${reply.statusCode}).',
        );
      }
    }
    return {'ok': true};
  }
}
