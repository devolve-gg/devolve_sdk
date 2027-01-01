import 'dart:convert';

import 'package:atproto_identity/atproto_identity.dart';
import 'package:devolve_atproto/player_service_auth.dart';
import 'package:devolve_oauth/devolve_oauth.dart' show SafeHttpClient;
import 'package:did_plc/did_plc.dart' show KeyManager, KeyType;

import '../appview_store.dart';
import 'guest_session_signer.dart';

/// Exchanges single-use PDS proofs for AppView sessions.
final class PlayerServiceAuth {
  PlayerServiceAuth({
    required this.origin,
    required this.store,
    required this.tokens,
    IdentityResolver? resolver,
  }) : _http = resolver == null ? SafeHttpClient() : null {
    _resolver = _SigningKeyCache(
      resolver ?? HttpIdentityResolver(httpClient: _http),
    );
  }

  final Uri origin;
  final AppViewStore store;
  final GuestSessionSigner tokens;
  final SafeHttpClient? _http;
  late final _SigningKeyCache _resolver;
  static const _lifetime = Duration(seconds: 120);

  Map<String, dynamic> get didDocument => {
    '@context': ['https://www.w3.org/ns/did/v1'],
    'id': appViewDid(origin),
    'service': [
      {
        'id': playerSessionService,
        'type': 'DevolveAppView',
        'serviceEndpoint': origin.origin,
      },
    ],
  };

  Future<Map<String, dynamic>?> exchange(
    String authorization, {
    bool publisher = false,
  }) async {
    if (!authorization.startsWith('Bearer ') || authorization.length > 8192) {
      return null;
    }
    final parts = authorization.substring(7).split('.');
    if (parts.length != 3) return null;
    try {
      final header = _decodeSegment(parts.first);
      if (header is! Map) return null;
      final type = header['typ'];
      if (type != null && (type is! String || type.toLowerCase() != 'jwt')) {
        return null;
      }
      final payload = _decodeSegment(parts[1]);
      if (payload is! Map) return null;
      final issuer = payload['iss'];
      final jti = payload['jti'];
      final expiry = payload['exp'];
      final audience = payload['aud'];
      final now = _seconds;
      if (issuer is! String ||
          issuer.length > 2048 ||
          !issuer.startsWith('did:') ||
          jti is! String ||
          jti.isEmpty ||
          jti.length > 128 ||
          expiry is! int ||
          expiry <= now ||
          expiry > now + _lifetime.inSeconds ||
          (audience != appViewDid(origin) &&
              audience != playerSessionAudience(origin))) {
        return null;
      }
      final did = await verifyServiceAuth(
        authorization,
        serviceDid: audience as String,
        resolver: _resolver,
        expectedLxm: publisher
            ? 'gg.devolve.auth.createPublisherSession'
            : playerSessionMethod,
        maxTokenLifetime: _lifetime,
      );
      final key = (await _resolver.resolve(did)).signingKey!;
      final algorithm = switch (const KeyManager()
          .decodeMultibasePublicKey(key)
          .type) {
        KeyType.secp256k1 => 'ES256K',
        KeyType.p256 => 'ES256',
      };
      if (header['alg'] != algorithm) return null;
      if (expiry <= _seconds ||
          !store.consumePlayerServiceProof(did, jti, expiry, _seconds)) {
        return null;
      }
      if (publisher) {
        if (store.isDidBlocked(did) ||
            (did.startsWith('did:web:') && !store.isDidWebApproved(did))) {
          return null;
        }
        return store.issuePublisher(
          did,
          permissions: const {'analytics', 'realtime'},
        );
      }
      return {
        'did': did,
        'session': tokens.mintGuestSession(did, guest: false),
      };
    } on Exception {
      return null;
    }
  }

  static int get _seconds => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  static Object? _decodeSegment(String encoded) =>
      jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(encoded))));

  void close() => _http?.close();
}

final class _SigningKeyCache implements IdentityResolver {
  _SigningKeyCache(this._inner);
  final IdentityResolver _inner;
  final _keys = <String, ({DateTime until, ResolvedIdentity identity})>{};
  final _pending = <String, Future<ResolvedIdentity>>{};

  @override
  Future<ResolvedIdentity> resolve(String did) async {
    final cached = _keys.remove(did);
    if (cached != null && DateTime.now().isBefore(cached.until)) {
      _keys[did] = cached;
      return cached.identity;
    }
    final active = _pending[did];
    if (active != null) return active;
    if (_pending.length >= 32) {
      throw const IdentityException('Player verification is busy.');
    }
    final request = _inner.resolve(did);
    _pending[did] = request;
    try {
      final identity = await request;
      if (identity.did != did || identity.signingKey == null) {
        throw const IdentityException('No signing key for the player DID.');
      }
      if (_keys.length >= 512) _keys.remove(_keys.keys.first);
      _keys[did] = (
        until: DateTime.now().add(const Duration(minutes: 1)),
        identity: identity,
      );
      return identity;
    } finally {
      _pending.remove(did);
    }
  }
}
