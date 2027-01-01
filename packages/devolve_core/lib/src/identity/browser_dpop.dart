import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';

import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:pointycastle/digests/sha256.dart';
import 'package:web/web.dart' as web;

extension type _CryptoKeyPair(JSObject _) implements JSObject {
  external web.CryptoKey get publicKey;
  external web.CryptoKey get privateKey;
}

String oauthRandom() {
  final random = Random.secure();
  return base64Url
      .encode(List.generate(32, (_) => random.nextInt(256)))
      .replaceAll('=', '');
}

String _base64(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');
String _json64(Map<String, Object?> value) =>
    _base64(utf8.encode(jsonEncode(value)));

/// The library stores a key ID in its session. The private key stays in WebCrypto.
final class BrowserDPoPSigner implements DPoPSigner {
  web.CryptoKey? _private;
  String? _id;

  @override
  Future<DPoPKeyPair> generateKeyPair() async {
    final subtle = web.window.crypto.subtle;
    final pair =
        await subtle
                .generateKey(
                  {'name': 'ECDSA', 'namedCurve': 'P-256'}.jsify()! as JSObject,
                  false,
                  ['sign'.toJS, 'verify'.toJS].toJS,
                )
                .toDart
            as _CryptoKeyPair;
    final jwk =
        (await subtle.exportKey('jwk', pair.publicKey).toDart).dartify() as Map;
    final publicKey = jsonEncode({
      for (final key in ['kty', 'crv', 'x', 'y']) key: jwk[key],
    });
    final id = oauthRandom();
    await _keyTransaction((store) => store.put(pair.privateKey, id.toJS));
    _id = id;
    _private = pair.privateKey;
    return DPoPKeyPair(publicKey: publicKey, privateKey: id);
  }

  @override
  Future<String> createProof({
    required String htm,
    required String htu,
    required DPoPKeyPair keyPair,
    String? nonce,
    String? accessToken,
  }) async {
    final key = _private;
    if (key == null || _id != keyPair.privateKey) {
      throw StateError('The browser OAuth key is unavailable.');
    }
    final header = _json64({
      'typ': 'dpop+jwt',
      'alg': 'ES256',
      'jwk': jsonDecode(keyPair.publicKey),
    });
    final body = _json64({
      'htm': htm,
      'htu': htu,
      'jti': oauthRandom(),
      'iat': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      'nonce': ?nonce,
      if (accessToken != null)
        'ath': _base64(SHA256Digest().process(utf8.encode(accessToken))),
    });
    final input = '$header.$body';
    final signature =
        await web.window.crypto.subtle
                .sign(
                  {'name': 'ECDSA', 'hash': 'SHA-256'}.jsify()! as JSObject,
                  key,
                  utf8.encode(input).toJS,
                )
                .toDart
            as JSArrayBuffer;
    return '$input.${_base64(signature.toDart.asUint8List())}';
  }

  Future<void> close() async {
    final id = _id;
    _id = null;
    _private = null;
    if (id != null) await _keyTransaction((store) => store.delete(id.toJS));
  }
}

Future<void> _keyTransaction(void Function(web.IDBObjectStore) action) async {
  final opening = web.window.indexedDB.open('devolve-player-oauth', 1);
  final opened = Completer<web.IDBDatabase>();
  opening.onupgradeneeded = ((web.Event _) {
    (opening.result as web.IDBDatabase).createObjectStore('keys');
  }).toJS;
  opening.onerror = ((web.Event _) {
    opened.completeError(
      StateError('Could not open browser OAuth key storage.'),
    );
  }).toJS;
  opening.onsuccess = ((web.Event _) {
    opened.complete(opening.result as web.IDBDatabase);
  }).toJS;
  final db = await opened.future;
  try {
    final tx = db.transaction('keys'.toJS, 'readwrite');
    final done = Completer<void>();
    tx.oncomplete = ((web.Event _) => done.complete()).toJS;
    tx.onabort = ((web.Event _) {
      done.completeError(
        StateError('Could not update browser OAuth key storage.'),
      );
    }).toJS;
    action(tx.objectStore('keys'));
    await done.future;
  } finally {
    db.close();
  }
}
