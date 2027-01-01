import 'dart:convert';
import 'dart:math';

import 'package:devolve_publishing/devolve_publishing.dart' show hashSecret;

/// Opaque operator credentials are valid only at the AppView that issued them.
class OperatorSessions {
  OperatorSessions(this.adminDids, {this.lifetime = const Duration(hours: 1)});

  final List<String> adminDids;
  final Duration lifetime;
  final _sessions = <String, ({String did, DateTime expires})>{};
  final _random = Random.secure();

  Map<String, dynamic>? issue(String verifiedDid) {
    if (!adminDids.contains(verifiedDid)) return null;
    final now = DateTime.now().toUtc();
    _sessions.removeWhere((_, session) => !session.expires.isAfter(now));
    if (_sessions.length >= 1024) _sessions.remove(_sessions.keys.first);
    final expires = now.add(lifetime);
    final bytes = List.generate(32, (_) => _random.nextInt(256));
    final token = 'op_${base64Url.encode(bytes).replaceAll('=', '')}';
    _sessions[hashSecret(token)] = (did: verifiedDid, expires: expires);
    return {
      'did': verifiedDid,
      'session': token,
      'expiresAt': expires.toIso8601String(),
    };
  }

  bool authorized(String token) => actor(token) != null;

  String? actor(String token) {
    if (!token.startsWith('op_') || token.length != 46) return null;
    final session = _sessions[hashSecret(token)];
    return session != null &&
            session.expires.isAfter(DateTime.now()) &&
            adminDids.contains(session.did)
        ? session.did
        : null;
  }

  void revoke(String token) => _sessions.remove(hashSecret(token));
}
