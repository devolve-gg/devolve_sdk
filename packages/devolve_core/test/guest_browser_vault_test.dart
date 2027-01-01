@TestOn('browser')
library;

import 'dart:convert';

import 'package:devolve_core/devolve_core.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

void main() {
  const did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
  final account = GuestDeviceAccount(
    did: did,
    handle: 'fixture.example.com',
    recoveryKey: Es256KeyPair.generate().privateJwk,
  );

  test(
    'migrates the plaintext guest account and restores it from the vault',
    () async {
      const key = 'devolve.guest-account:https://legacy.example.com';
      final origin = Uri.https('legacy.example.com');
      final store = encryptedBrowserGuestAccountStore(nodeUrl: origin);
      await store.clear();
      addTearDown(store.clear);
      web.window.localStorage.setItem(key, jsonEncode(account.toJson()));
      final migrated = await store.load();
      expect(migrated?.did, did);
      expect(migrated?.recoveryKey, account.recoveryKey);
      expect(web.window.localStorage.getItem(key), isNull);

      final restored = await encryptedBrowserGuestAccountStore(
        nodeUrl: origin,
      ).load();
      expect(restored?.recoveryKey, account.recoveryKey);
    },
  );

  test('passphrase storage requires the same passphrase to reopen', () async {
    final origin = Uri.https('passphrase.example.com');
    GuestAccountStore open(String passphrase) =>
        encryptedBrowserGuestAccountStore(
          nodeUrl: origin,
          passphrase: passphrase,
        );
    final store = open('test recovery passphrase');
    await store.clear();
    addTearDown(store.clear);
    await store.save(account);
    expect((await open('test recovery passphrase').load())?.did, did);
    await expectLater(open('different passphrase').load(), throwsA(anything));
    await store.clear();
    expect(await store.load(), isNull);
  });
}
