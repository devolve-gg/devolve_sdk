import 'dart:io';

import 'package:devolve_credentials/devolve_credentials.dart';
import 'package:ffi/ffi.dart';
import 'package:test/test.dart';
import 'package:win32/win32.dart' as win;

// This opt-in test creates and removes a single, randomly named test key.
Future<void> _removeTestKey(String app, String id) async {
  if (Platform.isWindows) {
    final deleted = using(
      (arena) => win.CredDelete(
        '$app/$id'.toNativeUtf16(allocator: arena),
        win.CRED_TYPE_GENERIC,
        0,
      ),
    );
    expect(deleted, isNonZero);
  } else {
    final result = Platform.isMacOS
        ? await Process.run('/usr/bin/security', [
            'delete-generic-password',
            '-s',
            app,
            '-a',
            id,
          ])
        : await Process.run('/usr/bin/secret-tool', [
            'clear',
            'application',
            app,
            'id',
            id,
          ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
  }
}

void main() {
  test(
    'native vault reopens a saved key and fails closed after its removal',
    () async {
      expect(Platform.environment['DEVOLVE_CREDENTIAL_KEY_FILE'], isNull);
      final dir = await Directory.systemTemp.createTemp('devolve-vault-test-');
      addTearDown(() => dir.delete(recursive: true));
      final app =
          'Devolve Test ${dir.uri.pathSegments.where((s) => s.isNotEmpty).last}';
      CredentialVault vault() => CredentialVault(dir, app);
      final marker = File.fromUri(dir.uri.resolve('credential-key-id'));
      expect(await vault().checkKey(), isFalse);
      expect(await marker.exists(), isFalse);
      final encrypted = await vault().seal('session', 'test value');
      final id = await marker.readAsString();
      expect(id, matches(RegExp(r'^[a-zA-Z0-9_-]{32}$')));
      try {
        expect(await vault().checkKey(), isTrue);
        expect(await vault().open('session', encrypted), 'test value');
      } finally {
        await _removeTestKey(app, id);
      }
      await expectLater(vault().open('session', encrypted), throwsStateError);
      expect(await marker.readAsString(), id);
    },
    skip: Platform.environment['DEVOLVE_TEST_NATIVE_STORE'] == '1'
        ? false
        : 'Set DEVOLVE_TEST_NATIVE_STORE=1 to exercise the OS credential store.',
  );
}
