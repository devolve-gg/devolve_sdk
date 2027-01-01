import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// Failure reasons returned by [GuestSessionSigner.verifyGuestSession].
enum TokenProblem { malformed, badSignature, expired }

/// A verified `gs_` guest session payload.
class GuestSession {
  const GuestSession({
    required this.did,
    required this.expiresAt,
    this.handle,
    this.guest = true,
  });

  final String did;
  final int expiresAt;
  final String? handle;
  final bool guest;
}

/// Outcome of [GuestSessionSigner.verifyGuestSession].
class GuestSessionCheck {
  const GuestSessionCheck.ok(this.session) : problem = null;
  const GuestSessionCheck.failed(this.problem) : session = null;

  final GuestSession? session;
  final TokenProblem? problem;
  bool get ok => session != null;
}

/// HMAC-SHA256 signer and verifier for reusable `gs_` guest session tokens
/// minted by `/ident/device-account` and `/ident/recover`.
class GuestSessionSigner {
  GuestSessionSigner(List<int> secret) : _secret = _deriveKey(secret) {
    if (secret.isEmpty) {
      throw ArgumentError.value(secret, 'secret', 'must not be empty');
    }
  }

  static List<int> _deriveKey(List<int> secret) => List.unmodifiable(
    sha256.convert([...utf8.encode('devolve:guest-session:v1:'), ...secret]).bytes,
  );

  /// Default guest session lifetime (30 days).
  static const defaultGuestTtl = Duration(days: 30);

  final List<int> _secret;
  final _random = Random.secure();

  String mintGuestSession(
    String did, {
    String? handle,
    bool guest = true,
    DateTime? now,
    Duration? ttl,
  }) {
    final at = now ?? DateTime.now().toUtc();
    final payload = jsonEncode({
      'did': did,
      'hd': ?handle,
      'gst': guest,
      'exp': at.add(ttl ?? defaultGuestTtl).millisecondsSinceEpoch,
      'jti': _nonce(),
    });
    final body = base64Url.encode(utf8.encode(payload));
    return 'gs_$body.${_mac('gs_$body')}';
  }

  GuestSessionCheck verifyGuestSession(String token, {required DateTime now}) {
    if (!token.startsWith('gs_')) {
      return const GuestSessionCheck.failed(TokenProblem.malformed);
    }
    final dot = token.indexOf('.');
    if (dot <= 4 || token.indexOf('.', dot + 1) != -1) {
      return const GuestSessionCheck.failed(TokenProblem.malformed);
    }
    final body = token.substring(3, dot);
    final mac = token.substring(dot + 1);
    if (!_fixedTimeEquals(mac, _mac('gs_$body'))) {
      return const GuestSessionCheck.failed(TokenProblem.badSignature);
    }
    final Map<String, dynamic> payload;
    try {
      payload =
          jsonDecode(utf8.decode(base64Url.decode(body)))
              as Map<String, dynamic>;
    } on FormatException {
      return const GuestSessionCheck.failed(TokenProblem.malformed);
    }
    final did = payload['did'];
    final exp = payload['exp'];
    final handle = payload['hd'];
    final guest = payload['gst'];
    if (did is! String || !did.startsWith('did:') || exp is! int) {
      return const GuestSessionCheck.failed(TokenProblem.malformed);
    }
    if (handle != null && handle is! String) {
      return const GuestSessionCheck.failed(TokenProblem.malformed);
    }
    if (guest != null && guest is! bool) {
      return const GuestSessionCheck.failed(TokenProblem.malformed);
    }
    if (now.millisecondsSinceEpoch >= exp) {
      return const GuestSessionCheck.failed(TokenProblem.expired);
    }
    return GuestSessionCheck.ok(
      GuestSession(
        did: did,
        expiresAt: exp,
        handle: handle is String ? handle : null,
        guest: guest is bool ? guest : true,
      ),
    );
  }

  /// Mints a short-lived HMAC-SHA256 play ticket (`pt_...`) compatible with
  /// `PlayTicketSigner` in `devolve_realtime` for `/play/<hostDid>/<tid>`.
  static ({String ticket, DateTime expiresAt}) mintPlayTicket({
    required String did,
    required String secret,
    bool? guest,
    String audience = 'devolve:play',
    String? hostDid,
    String? tid,
    Duration ttl = const Duration(seconds: 120),
    DateTime? now,
  }) {
    if (!did.startsWith('did:')) {
      throw ArgumentError.value(did, 'did', 'must be a DID');
    }
    if (secret.length < 16) {
      throw ArgumentError('Play ticket secret must be at least 16 characters');
    }
    final issuedAt = (now ?? DateTime.now()).toUtc();
    final expiresAt = issuedAt.add(ttl);
    final rng = Random.secure();
    final jti = base64Url
        .encode(List<int>.generate(16, (_) => rng.nextInt(256)))
        .replaceAll('=', '');
    final payload = <String, dynamic>{
      'sub': did,
      'gst': ?guest,
      'aud': audience,
      'jti': jti,
      'iat': issuedAt.millisecondsSinceEpoch ~/ 1000,
      'exp': expiresAt.millisecondsSinceEpoch ~/ 1000,
      if (hostDid != null && hostDid.isNotEmpty) 'host': hostDid,
      if (tid != null && tid.isNotEmpty) 'tid': tid,
    };
    final body = base64Url
        .encode(utf8.encode(jsonEncode(payload)))
        .replaceAll('=', '');
    final key = sha256
        .convert(utf8.encode('devolve:play-ticket:v1:$secret'))
        .bytes;
    final mac = Hmac(sha256, key).convert(utf8.encode(body)).bytes;
    final sig = base64Url.encode(mac).replaceAll('=', '');
    return (ticket: 'pt_$body.$sig', expiresAt: expiresAt);
  }

  String _mac(String input) =>
      base64Url.encode(Hmac(sha256, _secret).convert(utf8.encode(input)).bytes);

  String _nonce() {
    final bytes = List<int>.generate(12, (_) => _random.nextInt(256));
    return base64Url.encode(bytes);
  }

  static bool _fixedTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}
