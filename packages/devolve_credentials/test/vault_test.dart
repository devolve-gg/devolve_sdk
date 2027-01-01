import 'dart:io';

import 'package:devolve_credentials/devolve_credentials.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late File key;
  CredentialVault vault([String app = 'test']) =>
      CredentialVault(directory, app, keyFile: key);
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('devolve-vault-');
    addTearDown(() => directory.delete(recursive: true));
    key = File.fromUri(directory.uri.resolve('test.key'));
    await key.writeAsBytes(List.filled(32, 1));
    if (!Platform.isWindows) await Process.run('chmod', ['600', key.path]);
  });

  test(
    'fresh nonce, authenticated scope, tamper detection and restart',
    () async {
      const value = 'sensitive secret';
      final encrypted = await vault().seal('oauth', value);
      expect(encrypted, isNot(contains(value)));
      expect(await vault().seal('oauth', value), isNot(encrypted));
      expect(await vault().open('oauth', encrypted), value);
      await expectLater(vault().open('hosted', encrypted), throwsStateError);
      await expectLater(
        vault('other').open('oauth', encrypted),
        throwsStateError,
      );
      await expectLater(
        vault().open('oauth', encrypted.substring(0, 25)),
        throwsStateError,
      );
      await key.writeAsBytes(List.filled(32, 2));
      await expectLater(vault().open('oauth', encrypted), throwsStateError);
    },
  );

  test('invalid key files never fall back to plaintext', () async {
    expect(await vault().checkKey(), isTrue);
    if (!Platform.isWindows) {
      await Process.run('chmod', ['644', key.path]);
      await expectLater(vault().seal('oauth', 'secret'), throwsStateError);
      await Process.run('chmod', ['600', key.path]);
    }
    await key.writeAsString('short');
    await expectLater(vault().checkKey(), throwsStateError);
    await expectLater(vault().seal('oauth', 'secret'), throwsStateError);
    await key.delete();
    await expectLater(vault().seal('oauth', 'secret'), throwsStateError);
  });
}
