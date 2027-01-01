import 'dart:io';

import 'package:devolve_publishing/devolve_publishing.dart';

import '../auth.dart';
import '../capture_browser.dart';
import '../context.dart';
import '../storage/cli_state.dart';
import '../version.dart';
import 'command.dart';

final class _Check {
  const _Check(this.status, this.message);
  final String status, message;
  Json toJson() => {'status': status, 'message': message};

  @override
  String toString() => '[$status] $message';
}

final class DoctorCommand extends CliCommand {
  DoctorCommand(CliRuntime runtime)
    : super(
        runtime,
        'doctor',
        'Check local configuration, credentials, saved login and Chrome without contacting a service.',
      ) {
    argParser.addFlag(
      'require-login',
      negatable: false,
      help: 'Fail if this host has no usable saved publisher session.',
    );
  }

  String get _missing => options.flag('require-login') ? 'error' : 'warning';

  @override
  Future<Json> execute() async {
    final checks = <String, _Check>{};
    Context? installation;
    try {
      if (config != null && !await File(config!).exists()) {
        throw const FormatException();
      }
      installation = await context;
      checks['configuration'] = _Check(
        'ok',
        'Selected host ${installation.host.origin}',
      );
    } catch (_) {
      checks['configuration'] = const _Check(
        'error',
        'Cannot read the selected configuration. Check --config or run devolve set-host.',
      );
    }

    if (installation == null) {
      const skipped = _Check('skipped', 'Fix the configuration first.');
      checks['credentials'] = skipped;
      checks['login'] = skipped;
    } else {
      final store = SessionFile(
        CliState.sessionFile(installation),
        CliState.credentialVault(installation),
      );
      final credentials = await _credentials(store);
      checks['credentials'] = credentials;
      checks['login'] = credentials.status == 'error'
          ? const _Check('skipped', 'Fix credential storage first.')
          : await _login(store);
    }
    checks['browser'] = await _browser();
    final ok = checks.values.every((check) => check.status != 'error');
    if (io.json)
      return {
        'ok': ok,
        'cli': versionInfo,
        'checks': checks.map((k, v) => MapEntry(k, v.toJson())),
      };
    return {
      'cli': 'devolve $cliVersion ($cliTarget, $cliRevision)',
      ...checks,
      'ok': ok,
    };
  }

  Future<_Check> _credentials(SessionFile store) async {
    try {
      final directory = store.vault.directory;
      if (await FileSystemEntity.type(directory.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        await CliState.checkDirectory(directory);
      }
      if (await store.vault.checkKey()) {
        final fileKey = Platform.environment.containsKey(
          'DEVOLVE_CREDENTIAL_KEY_FILE',
        );
        return _Check(
          'ok',
          fileKey
              ? 'Private key file is readable.'
              : 'OS credential key is readable.',
        );
      }
      if (Platform.isLinux && !await File('/usr/bin/secret-tool').exists()) {
        return _Check(
          _missing,
          'Install libsecret-tools or set DEVOLVE_CREDENTIAL_KEY_FILE before signing in.',
        );
      }
      return const _Check(
        'warning',
        'No key saved yet. Login will initialize the OS credential store.',
      );
    } on StateError catch (error) {
      return _Check('error', error.message);
    } catch (_) {
      return const _Check(
        'error',
        'Check access to the CLI state directory and configured key.',
      );
    }
  }

  Future<_Check> _login(SessionFile store) async {
    try {
      final stored = await store.inspect();
      if (stored == null) {
        return _Check(
          _missing,
          'No saved login. Run devolve login before publishing.',
        );
      }
      final session = stored.session;
      if (!validDid(session.sub) || session.accessToken.isEmpty) {
        return const _Check(
          'error',
          'Invalid publisher session. Sign in again.',
        );
      }
      if (session.expiresAt?.isBefore(DateTime.now()) == true) {
        if (session.refreshToken?.isNotEmpty == true) {
          return _Check(
            _missing,
            'Access token expired. Run devolve whoami to try refreshing it.',
          );
        }
        return const _Check('error', 'Session expired. Sign in again.');
      }
      if (stored.legacy) {
        return const _Check(
          'warning',
          'Legacy session. Run devolve whoami to encrypt it.',
        );
      }
      return _Check(
        'ok',
        'Saved session for ${session.sub}. Run devolve whoami to verify online.',
      );
    } catch (_) {
      return const _Check(
        'error',
        'Cannot read the saved session. Check the credential key and sign in again.',
      );
    }
  }

  Future<_Check> _browser() async {
    try {
      final stat = await File(chromeExecutable()).stat();
      if (stat.type == FileSystemEntityType.file &&
          (Platform.isWindows || stat.mode & 0x49 != 0)) {
        return const _Check(
          'ok',
          'Chrome or Chromium available for screenshot capture.',
        );
      }
    } on PublishingException {
      // Chrome is optional for local development and ordinary publishing.
    }
    return const _Check(
      'warning',
      'For screenshot capture install Chrome or Chromium, or set CHROME_EXECUTABLE.',
    );
  }
}
