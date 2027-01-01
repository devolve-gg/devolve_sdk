import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

/// Stores a guest account encrypted with AES-GCM. The device key is a
/// non-extractable CryptoKey, or is derived from a caller-supplied passphrase.
final class BrowserGuestVault {
  BrowserGuestVault(this.name, {this.passphrase});

  final String name;
  final String? passphrase;
  static const _store = 'vault';
  static const _deviceKeyId = 'device-key';
  String get _accountId => 'account:$name';
  static final _usage = ['encrypt'.toJS, 'decrypt'.toJS].toJS;

  Future<String?> load() async {
    final raw = await _access<JSAny?>(
      'readonly',
      (store) => store.get(_accountId.toJS),
    );
    if (raw == null) return null;
    final envelope = jsonDecode((raw as JSString).toDart) as Map;
    if (envelope['version'] != 1 ||
        (envelope.containsKey('salt') != (passphrase != null))) {
      throw StateError('Guest vault passphrase or format does not match.');
    }
    final salt = passphrase == null
        ? null
        : base64Decode(envelope['salt'] as String);
    final key = await _key(salt);
    final clear =
        await web.window.crypto.subtle
                .decrypt(
                  _algorithm(base64Decode(envelope['iv'] as String)),
                  key,
                  base64Decode(envelope['data'] as String).toJS,
                )
                .toDart
            as JSArrayBuffer;
    return utf8.decode(clear.toDart.asUint8List());
  }

  Future<void> save(String value) async {
    final salt = passphrase == null ? null : _random(16);
    final iv = _random(12);
    final key = await _key(salt);
    final ciphertext =
        await web.window.crypto.subtle
                .encrypt(_algorithm(iv), key, utf8.encode(value).toJS)
                .toDart
            as JSArrayBuffer;
    final envelope = jsonEncode({
      'version': 1,
      'iv': base64Encode(iv),
      if (salt != null) 'salt': base64Encode(salt),
      'data': base64Encode(ciphertext.toDart.asUint8List()),
    });
    await _access<JSAny?>(
      'readwrite',
      (store) => store.put(envelope.toJS, _accountId.toJS),
    );
  }

  Future<void> clear() async {
    await _access<JSAny?>(
      'readwrite',
      (store) => store.delete(_accountId.toJS),
    );
  }

  Uint8List _random(int length) {
    final bytes = Uint8List(length).toJS;
    web.window.crypto.getRandomValues(bytes);
    return bytes.toDart;
  }

  JSObject _algorithm(Uint8List iv) => JSObject()
    ..['name'] = 'AES-GCM'.toJS
    ..['iv'] = iv.toJS
    ..['additionalData'] = utf8.encode(_accountId).toJS;

  static JSObject get _aes => JSObject()
    ..['name'] = 'AES-GCM'.toJS
    ..['length'] = 256.toJS;

  Future<web.CryptoKey> _key(Uint8List? salt) async {
    final crypto = web.window.crypto.subtle;
    if (salt != null) {
      final password = await crypto
          .importKey(
            'raw',
            utf8.encode(passphrase!).toJS,
            'PBKDF2'.toJS,
            false,
            ['deriveKey'.toJS].toJS,
          )
          .toDart;
      final parameters = JSObject()
        ..['name'] = 'PBKDF2'.toJS
        ..['hash'] = 'SHA-256'.toJS
        ..['iterations'] = 600000.toJS
        ..['salt'] = salt.toJS;
      return (await crypto
              .deriveKey(parameters, password, _aes, false, _usage)
              .toDart)
          as web.CryptoKey;
    }

    final existing = await _access<JSAny?>(
      'readonly',
      (store) => store.get(_deviceKeyId.toJS),
    );
    if (existing != null) return existing as web.CryptoKey;
    final generated =
        (await crypto.generateKey(_aes, false, _usage).toDart) as web.CryptoKey;
    // Read and insert in a single write transaction so first-use tabs share
    // one key even if both called generateKey.
    final db = await _open();
    try {
      final tx = db.transaction(_store.toJS, 'readwrite');
      final store = tx.objectStore(_store);
      final request = store.get(_deviceKeyId.toJS);
      JSAny? key;
      request.onsuccess = ((web.Event _) {
        key = request.result ?? generated;
        if (request.result == null) store.add(generated, _deviceKeyId.toJS);
      }).toJS;
      await _complete(tx);
      return key as web.CryptoKey;
    } finally {
      db.close();
    }
  }

  static Future<web.IDBDatabase> _open() {
    final request = web.window.indexedDB.open('devolve-dart-guest-vault', 1);
    final result = Completer<web.IDBDatabase>();
    request.onupgradeneeded = ((web.Event _) {
      (request.result as web.IDBDatabase).createObjectStore(_store);
    }).toJS;
    request.onsuccess = ((web.Event _) => result.complete(
      request.result as web.IDBDatabase,
    )).toJS;
    request.onerror = ((web.Event _) {
      result.completeError(
        StateError(request.error?.message ?? 'Could not open guest vault.'),
      );
    }).toJS;
    return result.future;
  }

  static Future<void> _complete(web.IDBTransaction tx) {
    final result = Completer<void>();
    tx.oncomplete = ((web.Event _) => result.complete()).toJS;
    tx.onabort = ((web.Event _) {
      result.completeError(
        StateError(tx.error?.message ?? 'Guest vault transaction aborted.'),
      );
    }).toJS;
    return result.future;
  }

  static Future<T> _access<T extends JSAny?>(
    String mode,
    web.IDBRequest Function(web.IDBObjectStore) action,
  ) async {
    final db = await _open();
    try {
      final tx = db.transaction(_store.toJS, mode);
      final request = action(tx.objectStore(_store));
      await _complete(tx);
      return request.result as T;
    } finally {
      db.close();
    }
  }
}
