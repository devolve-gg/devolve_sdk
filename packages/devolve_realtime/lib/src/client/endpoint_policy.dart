/// Origins configured by the game for one kind of realtime credential.
final class RealtimeEndpointPolicy {
  RealtimeEndpointPolicy(Iterable<String> configured)
    : origins = Set.unmodifiable(
        configured.map((raw) {
          final uri = Uri.parse(raw);
          if ((uri.path.isNotEmpty && uri.path != '/') || uri.hasQuery) {
            throw ArgumentError(
              'Configure a realtime origin without a path or query',
            );
          }
          return originOf(uri);
        }),
      );

  final Set<String> origins;

  static String originOf(Uri uri) {
    final secure = uri.scheme == 'https' || uri.scheme == 'wss';
    final clear = uri.scheme == 'http' || uri.scheme == 'ws';
    final loopback = const {'localhost', '127.0.0.1', '::1'}.contains(uri.host);
    if (uri.host.isEmpty ||
        uri.authority.contains('@') ||
        uri.hasFragment ||
        !RegExp(r'^[a-zA-Z0-9._:-]+$').hasMatch(uri.host) ||
        (!secure && !(clear && loopback))) {
      throw ArgumentError(
        'Realtime connections require TLS or a loopback development host',
      );
    }
    return Uri(
      scheme: secure ? 'https' : 'http',
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
    ).origin;
  }

  void requireTrusted(Uri target) {
    if (!origins.contains(originOf(target))) {
      throw ArgumentError(
        'Realtime destination is outside the configured origins',
      );
    }
  }
}
