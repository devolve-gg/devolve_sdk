import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:devolve_core/devolve_core.dart' show Es256KeyPair;
import 'package:devolve_node/devolve_node.dart';
import 'package:test/test.dart';

import 'ident_test.dart' show FakePds;

/// Credential custody (docs/identity.md → "Credential custody"):
/// - the cipher itself (format, AAD binding, tampering, key handling,
///   fail-closed environment reads),
/// - the identity ladder storing ONLY encrypted passwords,
/// - the rotation operation end to end against a fake PDS (old
///   password dies, stored row re-encrypts), including the concurrent
///   same-DID race,
/// - the internal admin panel route.
Future<void> main() async {
  group('CredentialCipher', () {
    test('round-trips; ciphertext is versioned and randomized', () {
      final cipher = CredentialCipher.testKey();
      final a = cipher.encrypt('did:plc:a', 'hunter2-long-password');
      final b = cipher.encrypt('did:plc:a', 'hunter2-long-password');
      expect(a, startsWith('v1.'));
      expect(a, isNot(equals('hunter2-long-password')));
      expect(a, isNot(equals(b))); // fresh nonce per record
      expect(cipher.decrypt('did:plc:a', a), 'hunter2-long-password');
      expect(CredentialCipher.isEncrypted(a), isTrue);
      expect(CredentialCipher.isEncrypted('plaintext-row'), isFalse);
    });

    test('binds the ciphertext to the DID (AAD)', () {
      final cipher = CredentialCipher.testKey();
      final stored = cipher.encrypt('did:plc:a', 'pw');
      expect(() => cipher.decrypt('did:plc:b', stored),
          throwsA(isA<CredentialCipherException>()));
    });

    test('rejects tampering and wrong keys with clear errors', () {
      final cipher = CredentialCipher.testKey();
      final stored = cipher.encrypt('did:plc:a', 'pw');
      final parts = stored.split('.');
      final replacement = parts[2].startsWith('A') ? 'B' : 'A';
      parts[2] = replacement + parts[2].substring(1);
      expect(() => cipher.decrypt('did:plc:a', parts.join('.')),
          throwsA(isA<CredentialCipherException>()));
      final other = CredentialCipher(Uint8List.fromList(
          List.generate(32, (i) => 255 - i)));
      expect(() => other.decrypt('did:plc:a', stored),
          throwsA(isA<CredentialCipherException>()
              .having((e) => e.message, 'message',
                  contains('DEVOLVE_CREDENTIALS_KEY'))));
    });

    test('a pre-encryption (plaintext) row fails closed with guidance',
        () {
      final cipher = CredentialCipher.testKey();
      expect(() => cipher.decrypt('did:plc:a', 'old-plaintext-password'),
          throwsA(isA<CredentialCipherException>()
              .having((e) => e.message, 'message',
                  contains('re-provision'))));
    });

    test('fromEnvironment: missing key fails closed naming the env var',
        () {
      expect(
          () => CredentialCipher.fromEnvironment(environment: {}),
          throwsA(isA<CredentialKeyException>()
              .having((e) => e.message, 'message',
                  allOf(contains('DEVOLVE_CREDENTIALS_KEY'),
                      contains('fail')))));
      expect(
          () => CredentialCipher.fromEnvironment(
              environment: {'DEVOLVE_CREDENTIALS_KEY': '  '}),
          throwsA(isA<CredentialKeyException>()));
    });

    test('fromEnvironment: rejects non-base64 and wrong lengths', () {
      expect(
          () => CredentialCipher.fromEnvironment(environment: {
                'DEVOLVE_CREDENTIALS_KEY': '!!!not-base64!!!'
              }),
          throwsA(isA<CredentialKeyException>()));
      expect(
          () => CredentialCipher.fromEnvironment(environment: {
                'DEVOLVE_CREDENTIALS_KEY': base64.encode(List.filled(16, 7))
              }),
          throwsA(isA<CredentialKeyException>()
              .having((e) => e.message, 'message', contains('32 bytes'))));
    });

    test('fromEnvironment: accepts base64 and base64url of 32 bytes', () {
      final raw = List.generate(32, (i) => i * 3);
      final a = CredentialCipher.fromEnvironment(environment: {
        'DEVOLVE_CREDENTIALS_KEY': base64.encode(raw)
      });
      final b = CredentialCipher.fromEnvironment(environment: {
        'DEVOLVE_CREDENTIALS_KEY':
            base64Url.encode(raw).replaceAll('=', '')
      });
      final stored = a.encrypt('did:plc:x', 'pw');
      expect(b.decrypt('did:plc:x', stored), 'pw');
    });
  });

  group('identity ladder stores only encrypted credentials', () {
    late CustodyNode node;

    setUp(() async {
      node = await CustodyNode.start();
      addTearDown(node.stop);
    });

    test('device-account row is v1 ciphertext that decrypts correctly',
        () async {
      final did = await node.createDeviceAccount();
      final stored = node.store.guestCredentialFor(did);
      expect(stored, isNotNull);
      expect(CredentialCipher.isEncrypted(stored!.password), isTrue,
          reason: 'the raw stored row must not contain the password');
      expect(stored.password, isNot(contains('generated')));
      final plain = node.cipher.decrypt(did, stored.password, purpose: 'password');
      expect(node.pds.passwordsByHandle[stored.handle], plain);
    });
  });
}


/// One node under test: a real [SessionListener] with the identity ladder
/// (FakePds), optional panel, and a rotator wired like the stock node.
class CustodyNode {
  CustodyNode._(
    this.listener,
    this.store,
    this.tokens,
    this.pds,
    this.cipher,
    this.repoWriter,
  );

  final SessionListener listener;
  final AppViewStore store;
  final GuestSessionSigner tokens;
  final FakePds pds;
  final CredentialCipher cipher;
  final GuestRepoWriter repoWriter;

  Uri get base => Uri.parse('http://127.0.0.1:${listener.port}');

  static Future<CustodyNode> start({
    bool withPanel = false,
    bool identity = true,
  }) async {
    final pds = FakePds();
    await pds.start();
    final store = AppViewStore.open(':memory:');
    final tokens = GuestSessionSigner('custody-test-secret'.codeUnits);
    final cipher = CredentialCipher.testKey();
    final repoWriter = GuestRepoWriter(pdsUrl: Uri.parse(pds.origin));
    final ident = identity
        ? GuestIdentityApi(
            tokens: tokens,
            store: store,
            guests: HttpGuestAccountHost(
              pdsUrl: Uri.parse(pds.origin),
              serviceKey: pds.adminPassword,
            ),
            publicBaseUrl: 'http://127.0.0.1:9',
            throttle: IpThrottle(maxPerWindow: 10000),
            cipher: cipher,
          )
        : null;
    final listener = SessionListener(
      store: store,
      throttle: IpThrottle(maxPerWindow: 10000),
      ident: ident,
    );
    await listener.start(port: 0, address: '127.0.0.1');
    return CustodyNode._(
      listener,
      store,
      tokens,
      pds,
      cipher,
      repoWriter,
    );
  }

  /// Creates a device account over the real route; returns the DID.
  Future<String> createDeviceAccount() async {
    final keys = Es256KeyPair.generate();
    final response = await http.post(
      base.replace(path: '/ident/device-account'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'rotationPubJwk': keys.publicJwk}),
    );
    expect(response.statusCode, 200, reason: response.body);
    return (jsonDecode(response.body) as Map<String, dynamic>)['did']
        as String;
  }

  Future<http.Response> post(
    String path,
    Map<String, dynamic> body, {
    String? bearer,
  }) =>
      http.post(
        base.replace(path: path),
        headers: {
          'Content-Type': 'application/json',
          if (bearer != null) 'Authorization': 'Bearer $bearer',
        },
        body: jsonEncode(body),
      );

  Future<void> stop() async {
    await listener.close();
    await pds.stop();
    await repoWriter.close();
    store.close();
  }
}
