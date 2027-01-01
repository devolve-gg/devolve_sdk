import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Verified claims extracted from a short-lived signed play ticket (`pt_...`).
class PlayTicket {
  const PlayTicket({
    required this.did,
    required this.audience,
    required this.issuedAt,
    required this.expiresAt,
    this.jti,
    this.guest,
    this.hostDid,
    this.tid,
  });

  /// Verified player DID (`did:plc:...` or `did:web:...`).
  final String did;

  /// Missing on tickets issued before the issuer distinguished guest accounts.
  final bool? guest;

  /// Ticket audience (default `devolve:play`).
  final String audience;

  /// Unique single-use ticket identifier (128-bit random base64url).
  final String? jti;

  /// Optional world host DID binding.
  final String? hostDid;

  /// Optional world TID binding.
  final String? tid;

  final DateTime issuedAt;
  final DateTime expiresAt;
}

/// Issues and verifies short-lived HMAC-SHA256 play tickets (`pt_...`) for
/// `/play/<hostDid>/<tid>` WebSocket joins.
///
/// Format: `pt_<base64url(payloadJson)>.<base64url(hmacSha256(key, payloadB64))>`
///
/// The signing key is derived from the configured secret with domain
/// separation (`SHA-256("devolve:play-ticket:v1:" || secret)`).
class PlayTicketSigner {
  PlayTicketSigner(
    String secret, {
    this.audience = defaultAudience,
    this.clockSkew = const Duration(seconds: 30),
  }) : _key = _deriveKey(secret) {
    if (secret.length < 16) {
      throw ArgumentError('Play ticket secret must be at least 16 characters');
    }
  }

  static const String prefix = 'pt_';
  static const String defaultAudience = 'devolve:play';

  final String audience;
  final Duration clockSkew;
  final Uint8List _key;
  final _consumedJtis = <String, int>{};
  static const _maxConsumedJtis = 16384;

  static Uint8List _deriveKey(String secret) => Uint8List.fromList(
    sha256.convert(utf8.encode('devolve:play-ticket:v1:$secret')).bytes,
  );

  /// Mints a short-lived play ticket bound to [did] and optionally to a
  /// specific world (`[hostDid]` / `[tid]`).
  String issue({
    required String did,
    bool? guest,
    String? hostDid,
    String? tid,
    Duration ttl = const Duration(seconds: 120),
    DateTime? now,
  }) {
    if (!did.startsWith('did:')) {
      throw ArgumentError.value(did, 'did', 'must be a DID');
    }
    final issuedAt = (now ?? DateTime.now()).toUtc();
    final expiresAt = issuedAt.add(ttl);
    final rng = Random.secure();
    final jti = _b64Encode(List<int>.generate(16, (_) => rng.nextInt(256)));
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
    final body = _b64Encode(utf8.encode(jsonEncode(payload)));
    final mac = _sign(body);
    return '$prefix$body.${_b64Encode(mac)}';
  }

  /// Verifies [token] and returns its [PlayTicket] claims, or `null` if
  /// malformed, forged, expired, replayed, wrong audience, or mismatched world
  /// binding.
  PlayTicket? verify(
    String token, {
    String? expectedHostDid,
    String? expectedTid,
    bool singleUse = true,
    DateTime? now,
  }) {
    if (!token.startsWith(prefix)) return null;
    final rest = token.substring(prefix.length);
    final dot = rest.indexOf('.');
    if (dot <= 0 || dot != rest.lastIndexOf('.')) return null;
    final body = rest.substring(0, dot);
    final sigB64 = rest.substring(dot + 1);
    final expectedMac = _sign(body);
    final providedMac = _b64Decode(sigB64);
    if (providedMac == null || !_constantTimeEquals(expectedMac, providedMac)) {
      return null;
    }
    final rawBytes = _b64Decode(body);
    if (rawBytes == null) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(rawBytes));
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, dynamic>) return null;
    final sub = decoded['sub'];
    final guest = decoded['gst'];
    if (guest != null && guest is! bool) return null;
    final aud = decoded['aud'];
    final iat = decoded['iat'];
    final exp = decoded['exp'];
    if (sub is! String || !sub.startsWith('did:')) return null;
    if (aud != audience) return null;
    if (iat is! int || exp is! int || exp <= iat) return null;

    final currentSec = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch ~/ 1000;
    final skewSec = clockSkew.inSeconds;
    if (currentSec > exp + skewSec) return null;
    if (iat > currentSec + skewSec) return null;

    final host = decoded['host'];
    final tid = decoded['tid'];
    final jti = decoded['jti'];
    if (host != null && (host is! String || host.isEmpty)) return null;
    if (tid != null && (tid is! String || tid.isEmpty)) return null;
    if (jti != null && (jti is! String || jti.isEmpty)) return null;
    if (expectedHostDid != null && host != expectedHostDid) {
      return null;
    }
    if (expectedTid != null && tid != expectedTid) {
      return null;
    }
    if (singleUse && jti is String) {
      _consumedJtis.removeWhere((_, expSec) => expSec < currentSec);
      if (_consumedJtis.containsKey(jti)) return null;
      if (_consumedJtis.length >= _maxConsumedJtis) {
        _consumedJtis.remove(_consumedJtis.keys.first);
      }
      _consumedJtis[jti] = exp + skewSec;
    }
    return PlayTicket(
      did: sub,
      guest: guest as bool?,
      audience: aud as String,
      jti: jti as String?,
      hostDid: host as String?,
      tid: tid as String?,
      issuedAt: DateTime.fromMillisecondsSinceEpoch(iat * 1000, isUtc: true),
      expiresAt: DateTime.fromMillisecondsSinceEpoch(exp * 1000, isUtc: true),
    );
  }

  List<int> _sign(String body) =>
      Hmac(sha256, _key).convert(utf8.encode(body)).bytes;

  static String _b64Encode(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');

  static Uint8List? _b64Decode(String input) {
    try {
      return base64Url.decode(base64Url.normalize(input));
    } on FormatException {
      return null;
    }
  }

  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}
