import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

/// Returns true when [ip] matches an entry in [trustedProxies], which may
/// contain exact IP literals or CIDR ranges (e.g. `10.0.0.0/8`, `fc00::/7`).
bool _matchesProxy(String ip, Set<String> trustedProxies) {
  if (trustedProxies.contains(ip)) return true;
  final addr = InternetAddress.tryParse(ip);
  if (addr == null) return false;
  for (final entry in trustedProxies) {
    final slash = entry.indexOf('/');
    if (slash <= 0) continue;
    final net = InternetAddress.tryParse(entry.substring(0, slash));
    final prefixLen = int.tryParse(entry.substring(slash + 1));
    if (net == null || prefixLen == null || net.type != addr.type) continue;
    final a = addr.rawAddress;
    final b = net.rawAddress;
    final maxBits = a.length * 8;
    if (prefixLen < 0 || prefixLen > maxBits) continue;
    final fullBytes = prefixLen ~/ 8;
    final remBits = prefixLen % 8;
    var match = true;
    for (var i = 0; i < fullBytes; i++) {
      if (a[i] != b[i]) {
        match = false;
        break;
      }
    }
    if (match && remBits > 0) {
      final mask = (0xff << (8 - remBits)) & 0xff;
      if ((a[fullBytes] & mask) != (b[fullBytes] & mask)) match = false;
    }
    if (match) return true;
  }
  return false;
}

/// Resolves the client IP for throttling. When [trustedProxies] is non-empty
/// and the direct socket peer matches an explicit IP literal or CIDR range in
/// [trustedProxies], walks `X-Forwarded-For` from right to left and returns
/// the first IP not in [trustedProxies]. Otherwise returns the direct peer IP.
/// Wildcards (`*`) are ignored.
String resolveClientIp(
  HttpRequest request, {
  Set<String> trustedProxies = const {},
}) {
  final remote = request.connectionInfo?.remoteAddress.address ?? 'unknown';
  if (trustedProxies.isEmpty) return remote;
  if (!_matchesProxy(remote, trustedProxies)) return remote;
  final forwarded = request.headers['x-forwarded-for'] ?? const [];
  for (final field in forwarded.reversed) {
    for (final part in field.split(',').reversed) {
      final address = InternetAddress.tryParse(part.trim());
      if (address == null) continue;
      final ip = InternetAddress.fromRawAddress(address.rawAddress).address;
      if (!_matchesProxy(ip, trustedProxies)) {
        return ip;
      }
    }
  }
  return remote;
}

/// Normalizes an IP literal into a canonical rate-limit bucket:
/// - IPv4 addresses stay exact.
/// - IPv4-mapped IPv6 (`::ffff:a.b.c.d`) normalizes to IPv4.
/// - Native IPv6 addresses are masked to [ipv6PrefixBits] (default `/64`).
String rateLimitBucketForIp(String ip, {int ipv6PrefixBits = 64}) {
  final addr = InternetAddress.tryParse(ip);
  if (addr != null && addr.type == InternetAddressType.IPv6) {
    final raw = addr.rawAddress;
    final isV4Mapped =
        raw.sublist(0, 10).every((b) => b == 0) &&
        raw[10] == 0xff &&
        raw[11] == 0xff;
    if (isV4Mapped) {
      return InternetAddress.fromRawAddress(
        raw.sublist(12),
        type: InternetAddressType.IPv4,
      ).address;
    }
    final bits = ipv6PrefixBits.clamp(0, 128);
    final prefix = Uint8List(16);
    final fullBytes = bits ~/ 8;
    final remBits = bits % 8;
    for (var i = 0; i < fullBytes; i++) {
      prefix[i] = raw[i];
    }
    if (remBits > 0 && fullBytes < 16) {
      final mask = (0xff << (8 - remBits)) & 0xff;
      prefix[fullBytes] = raw[fullBytes] & mask;
    }
    return '${InternetAddress.fromRawAddress(prefix, type: InternetAddressType.IPv6).address}/$bits';
  }
  return ip;
}

/// Cross-origin upgrade gate: with a non-empty allowlist, the `Origin`
/// header must be present and exactly listed (after normalization: ASCII
/// lowercase, default ports stripped). Browsers always send Origin on
/// WebSocket upgrades; native clients must set it to one of the listed
/// origins. Entries are full origins — `https://game.example.com`; an empty
/// allowlist allows every origin (local development).
class OriginGate {
  OriginGate(List<String> origins)
      : _allowed = Set.of(origins.map(_normalize));

  final Set<String> _allowed;

  /// True when the Origin check is enforced.
  bool get enforced => _allowed.isNotEmpty;

  bool allowed(String? origin) {
    if (!enforced) return true;
    return origin != null && _allowed.contains(_normalize(origin));
  }

  static String _normalize(String origin) {
    final value = origin.trim().toLowerCase();
    final uri = Uri.tryParse(value);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return value;
    final port = uri.hasPort && uri.port != _defaultPort(uri.scheme)
        ? ':${uri.port}'
        : '';
    return '${uri.scheme}://${uri.host}$port';
  }

  static int _defaultPort(String scheme) => scheme == 'https' ? 443 : 80;
}

/// Routes where a sandboxed game iframe with an opaque `Origin: null` is
/// permitted when `"null"` is explicitly included in [OriginGate].
///
/// Privileged or non-game endpoints (`/v1/publisher/*`, `/operator/*`,
/// `/auth/start`, `/auth/operator/*`, `/auth/publisher-secret/*`, `/auth/result`,
/// `/internal/*`) intentionally reject `Origin: null` even when `"null"` is in
/// the configured `allowedOrigins`.
bool opaqueOriginAllowedForPath(String path) {
  return path == '/health' ||
      path == '/ident' ||
      path.startsWith('/ident/') ||
      path == '/v1/games' ||
      path.startsWith('/v1/games/') ||
      path == '/v1/activity' ||
      path.startsWith('/v1/activity/') ||
      path == '/v1/moderation' ||
      path == '/v1/play-events' ||
      path == '/v1/hosting' ||
      path.startsWith('/auth/player/');
}

/// Applies `Access-Control-Allow-Origin` respecting [originGate]. When
/// [originGate.enforced] is false (local dev), emits `*`; otherwise reflects
/// [origin] with `Vary: Origin` only when allowed. Never emits
/// `Access-Control-Allow-Credentials`, and restricts opaque `Origin: null` to
/// game-facing paths ([opaqueOriginAllowedForPath]).
void applyCorsHeaders(HttpRequest request, OriginGate originGate) {
  final origin = request.headers.value('Origin');
  if (!originGate.enforced) {
    request.response.headers.set(
      HttpHeaders.accessControlAllowOriginHeader,
      '*',
    );
  } else if (origin != null && originGate.allowed(origin)) {
    final isOpaque = origin.trim().toLowerCase() == 'null';
    if (isOpaque && !opaqueOriginAllowedForPath(request.uri.path)) {
      return;
    }
    request.response.headers.set(
      HttpHeaders.accessControlAllowOriginHeader,
      origin,
    );
    request.response.headers.set('Vary', 'Origin');
  }
}

/// Sliding-window per-IP throttle for connection attempts on the listener.
/// Buckets IPv6 addresses by `/64` and caps tracked entries with LRU eviction
/// to prevent memory exhaustion under spoofed/IPv6 floods.
class IpThrottle {
  IpThrottle({
    this.maxPerWindow = 30,
    this.window = const Duration(minutes: 1),
    this.maxTrackedIps = 8192,
    this.ipv6PrefixBits = 64,
  });

  /// Allowed attempts per [window] per IP bucket.
  final int maxPerWindow;
  final Duration window;
  final int maxTrackedIps;
  final int ipv6PrefixBits;

  final _attempts = <String, Queue<DateTime>>{};
  DateTime? _lastPrune;

  /// Records an attempt from [ip] and reports whether it fits the window.
  bool allow(String ip, [DateTime? now]) {
    final at = now ?? DateTime.now().toUtc();
    if (_attempts.length >= 1024 &&
        (_lastPrune == null || at.difference(_lastPrune!) >= window)) {
      prune(at);
      _lastPrune = at;
    }
    final key = rateLimitBucketForIp(ip, ipv6PrefixBits: ipv6PrefixBits);
    final existing = _attempts.remove(key);
    final stamps = existing ?? Queue<DateTime>();
    while (stamps.isNotEmpty && stamps.first.isBefore(at.subtract(window))) {
      stamps.removeFirst();
    }
    _attempts[key] = stamps; // move to MRU tail
    while (_attempts.length > maxTrackedIps) {
      _attempts.remove(_attempts.keys.first);
    }
    if (stamps.length >= maxPerWindow) return false;
    stamps.addLast(at);
    return true;
  }

  /// Drops state for IPs with no attempt inside the window.
  void prune([DateTime? now]) {
    final at = now ?? DateTime.now().toUtc();
    _attempts.removeWhere((_, stamps) {
      while (stamps.isNotEmpty &&
          stamps.first.isBefore(at.subtract(window))) {
        stamps.removeFirst();
      }
      return stamps.isEmpty;
    });
  }

  /// Tracked IPs (metrics/tests).
  int get trackedIps => _attempts.length;
}
