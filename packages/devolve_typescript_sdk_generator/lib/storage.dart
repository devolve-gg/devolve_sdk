part of 'api.dart';

@JS('indexedDB')
external web.IDBFactory? get _indexedDb;

bool get _inHostedFrame {
  final host = globalContext['devolve'];
  if (!host.isA<JSObject>() || !(host as JSObject)['url'].isA<JSString>()) {
    return false;
  }
  final location = web.window.location;
  return location.protocol == 'about:' && location.pathname == 'srcdoc';
}

bool get _canUseIndexedDb => !_inHostedFrame && _indexedDb != null;

@JS('crypto')
external web.Crypto get _crypto;

abstract class _Storage {
  Future<JSString?> read(String key);
  Future<void> write(String key, String value);
}

@JSExport()
class _StorageApi {
  _StorageApi(this._storage);
  final _Storage _storage;

  JSPromise<JSString?> get(String key) => _promise(() => _storage.read(key));
  JSPromise<JSAny?> set(String key, String value) => _promise(() async {
    await _storage.write(key, value);
    return null;
  });
}

KeystoreStorageRef _storageRef(_Storage storage) =>
    KeystoreStorageRef(createJSInteropWrapper(_StorageApi(storage)));

class _MemoryStorage implements _Storage {
  final _data = <String, String>{};

  @override
  Future<JSString?> read(String key) async => _data[key]?.toJS;

  @override
  Future<void> write(String key, String value) async => _data[key] = value;
}

class _HostedStorage implements _Storage {
  @override
  Future<JSString?> read(String key) async =>
      web.window.localStorage.getItem('devolve.keystore:$key')?.toJS;

  @override
  Future<void> write(String key, String value) async =>
      web.window.localStorage.setItem('devolve.keystore:$key', value);
}

class _IndexedDbStorage implements _Storage {
  _IndexedDbStorage(String? name) : _name = name ?? 'devolve-keystore';
  static const _store = 'identities';
  final String _name;

  Future<web.IDBDatabase> _open() {
    final request = _indexedDb!.open(_name, 1);
    final result = Completer<web.IDBDatabase>();
    request.onupgradeneeded = ((web.Event _) {
      (request.result as web.IDBDatabase).createObjectStore(_store);
    }).toJS;
    request.onsuccess = ((web.Event _) {
      result.complete(request.result as web.IDBDatabase);
    }).toJS;
    request.onerror = ((web.Event _) {
      result.completeError(
        StateError(request.error?.message ?? 'IndexedDB open failed'),
      );
    }).toJS;
    return result.future;
  }

  Future<JSAny?> _transaction(
    String mode,
    web.IDBRequest Function(web.IDBObjectStore) operation,
  ) async {
    final db = await _open();
    try {
      final tx = db.transaction(_store.toJS, mode);
      final request = operation(tx.objectStore(_store));
      final result = Completer<JSAny?>();
      tx.oncomplete = ((web.Event _) => result.complete(request.result)).toJS;
      tx.onabort = ((web.Event _) => result.completeError(
        StateError(tx.error?.message ?? 'IndexedDB transaction aborted'),
      )).toJS;
      return await result.future;
    } finally {
      db.close();
    }
  }

  @override
  Future<JSString?> read(String key) async =>
      await _transaction('readonly', (store) => store.get(key.toJS))
          as JSString?;

  @override
  Future<void> write(String key, String value) async {
    await _transaction('readwrite', (store) => store.put(value.toJS, key.toJS));
  }
}

/// Reads and writes the keystore envelope. The browser's WebCrypto API
/// performs key derivation and authenticated encryption.
///
/// In `'device'` mode (no passphrase), a non-extractable WebCrypto AES-GCM
/// [web.CryptoKey] is stored in a dedicated IndexedDB key store (or held in
/// memory when IndexedDB is unavailable) so raw key material is never written
/// alongside the ciphertext.
@JSExport()
class _EncryptedKeystore {
  _EncryptedKeystore(this._storage, this._key, this._passphrase);
  final KeystoreStorageRef _storage;
  final String _key;
  final String? _passphrase;
  web.CryptoKey? _memoryDeviceKey;

  static const _keyDbName = 'devolve-keystore-keys';
  static const _keyStoreName = 'keys';

  Future<web.CryptoKey?> _loadDeviceKey() async {
    if (!_canUseIndexedDb) return _memoryDeviceKey;
    final db = await _openKeyDb();
    try {
      final tx = db.transaction(_keyStoreName.toJS, 'readonly');
      final req = tx.objectStore(_keyStoreName).get(_key.toJS);
      final done = Completer<JSAny?>();
      tx.oncomplete = ((web.Event _) => done.complete(req.result)).toJS;
      tx.onabort = ((web.Event _) => done.complete(null)).toJS;
      return (await done.future) as web.CryptoKey?;
    } finally {
      db.close();
    }
  }

  Future<web.CryptoKey> _getOrCreateDeviceKey() async {
    final existing = await _loadDeviceKey();
    if (existing != null) return existing;
    final generated =
        await _crypto.subtle
                .generateKey(
                  _jsObject({'name': 'AES-GCM', 'length': 256}),
                  false, // non-extractable
                  _keyUsage,
                )
                .toDart
            as web.CryptoKey;
    if (!_canUseIndexedDb) {
      _memoryDeviceKey = generated;
      return generated;
    }
    final db = await _openKeyDb();
    try {
      final tx = db.transaction(_keyStoreName.toJS, 'readwrite');
      tx.objectStore(_keyStoreName).put(generated, _key.toJS);
      final done = Completer<void>();
      tx.oncomplete = ((web.Event _) => done.complete()).toJS;
      tx.onabort = ((web.Event _) => done.completeError(
        StateError(tx.error?.message ?? 'Keystore key write aborted'),
      )).toJS;
      await done.future;
    } finally {
      db.close();
    }
    return generated;
  }

  Future<web.IDBDatabase> _openKeyDb() {
    final request = _indexedDb!.open(_keyDbName, 1);
    final result = Completer<web.IDBDatabase>();
    request.onupgradeneeded = ((web.Event _) {
      (request.result as web.IDBDatabase).createObjectStore(_keyStoreName);
    }).toJS;
    request.onsuccess = ((web.Event _) {
      result.complete(request.result as web.IDBDatabase);
    }).toJS;
    request.onerror = ((web.Event _) {
      result.completeError(
        StateError(request.error?.message ?? 'Keystore DB open failed'),
      );
    }).toJS;
    return result.future;
  }

  JSPromise<KeystoreEntry?> load() => _promise(_load);

  Future<KeystoreEntry?> _load() async {
    final stored = (await _storage.get(_key).toDart)?.toDart;
    if (stored == null || stored.isEmpty) return null;
    try {
      final envelope = jsonDecode(stored) as Map<String, dynamic>;
      if (envelope['v'] != 1 && envelope['v'] != 2) return null;
      final web.CryptoKey key;
      if (envelope['mode'] == 'passphrase') {
        key = await _derive(_passphrase ?? '', _decode(envelope['salt']));
      } else if (envelope['mode'] == 'device') {
        final deviceKey = await _loadDeviceKey();
        if (deviceKey == null) return null;
        key = deviceKey;
      } else {
        throw const FormatException('Invalid keystore mode');
      }
      final bytes =
          await _crypto.subtle
                  .decrypt(
                    _gcm(_decode(envelope['iv'])),
                    key,
                    _decode(envelope['blob']).toJS,
                  )
                  .toDart
              as JSArrayBuffer;
      return KeystoreEntry(_jsonParse(utf8.decode(bytes.toDart.asUint8List())));
    } catch (_) {
      return null;
    }
  }

  JSPromise<JSAny?> save(KeystoreEntry entry) => _promise(() => _save(entry));

  Future<JSAny?> _save(KeystoreEntry entry) async {
    final passphrase = _passphrase;
    final salt = passphrase == null ? Uint8List(0) : _random(16);
    final key = passphrase == null
        ? await _getOrCreateDeviceKey()
        : await _derive(passphrase, salt);
    final iv = _random(12);
    final ciphertext =
        await _crypto.subtle
                .encrypt(
                  _gcm(iv),
                  key,
                  utf8.encode(jsonEncode(_map(entry))).toJS,
                )
                .toDart
            as JSArrayBuffer;
    await _storage
        .set(
          _key,
          jsonEncode({
            'v': 2,
            'mode': passphrase == null ? 'device' : 'passphrase',
            if (passphrase != null) 'salt': _encode(salt),
            'iv': _encode(iv),
            'blob': _encode(ciphertext.toDart.asUint8List()),
          }),
        )
        .toDart;
    return null;
  }

  JSPromise<JSAny?> clear() => _promise(() async {
    await _storage.set(_key, '').toDart;
    _memoryDeviceKey = null;
    if (_canUseIndexedDb) {
      final db = await _openKeyDb();
      try {
        final tx = db.transaction(_keyStoreName.toJS, 'readwrite');
        tx.objectStore(_keyStoreName).delete(_key.toJS);
        final done = Completer<void>();
        tx.oncomplete = ((web.Event _) => done.complete()).toJS;
        tx.onabort = ((web.Event _) => done.complete()).toJS;
        await done.future;
      } finally {
        db.close();
      }
    }
    return null;
  });
}

JSObject _gcm(Uint8List iv) => JSObject()
  ..['name'] = 'AES-GCM'.toJS
  ..['iv'] = iv.toJS;

JSArray<JSString> get _keyUsage => ['encrypt'.toJS, 'decrypt'.toJS].toJS;

Future<web.CryptoKey> _derive(String passphrase, Uint8List salt) async {
  final subtle = _crypto.subtle;
  final material = await subtle
      .importKey(
        'raw',
        utf8.encode(passphrase).toJS,
        'PBKDF2'.toJS,
        false,
        ['deriveKey'.toJS].toJS,
      )
      .toDart;
  final pbkdf2 = JSObject()
    ..['name'] = 'PBKDF2'.toJS
    ..['salt'] = salt.toJS
    ..['iterations'] = 150000.toJS
    ..['hash'] = 'SHA-256'.toJS;
  return await subtle
          .deriveKey(
            pbkdf2,
            material,
            _jsObject({'name': 'AES-GCM', 'length': 256}),
            false,
            _keyUsage,
          )
          .toDart
      as web.CryptoKey;
}

Uint8List _random(int length) =>
    (_crypto.getRandomValues(Uint8List(length).toJS) as JSUint8Array).toDart;

String _encode(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');
Uint8List _decode(String text) => base64Url.decode(base64Url.normalize(text));
