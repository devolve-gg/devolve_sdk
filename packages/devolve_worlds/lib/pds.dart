// AGPL-3.0-only with the client SDK additional permission in the repository LICENSE.

final _domain = RegExp(
  r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$',
);
final _internal = RegExp(
  r'\.(?:local|localhost|internal|arpa|onion|test|invalid)$',
);

bool _publicDomain(String host) =>
    host.length <= 253 && _domain.hasMatch(host) && !_internal.hasMatch(host);

/// AT Protocol uses domain-only did:web identifiers. Local fixtures can
/// supply a percent-encoded port when private networking is enabled.
Uri? webDidDocumentUri(String did, {required bool allowPrivateNetwork}) {
  if (!did.startsWith('did:web:')) return null;
  final host = did.substring('did:web:'.length);
  if (_publicDomain(host)) return Uri.https(host, '/.well-known/did.json');
  if (!allowPrivateNetwork) return null;
  final local = RegExp(r'^(localhost|127\.0\.0\.1)(?:%3[Aa]([0-9]{1,5}))?$')
      .firstMatch(host);
  if (local == null) return null;
  final port = int.tryParse(local[2] ?? '');
  if (port != null && (port < 1 || port > 65535)) return null;
  return Uri(
    scheme: 'http',
    host: local[1],
    port: port,
    path: '/.well-known/did.json',
  );
}

/// Extract the first AT Protocol PDS service for this DID. Network clients
/// must still enforce their DNS and outbound connection policies.
Uri? pdsOriginFromDocument(
  String did,
  Object? document, {
  bool allowPrivateNetwork = false,
}) {
  if (document is! Map || document['id'] != did) return null;
  final services = document['service'];
  if (services is! List) return null;
  for (final entry in services.whereType<Map>()) {
    if (entry['type'] != 'AtprotoPersonalDataServer' ||
        (entry['id'] != '#atproto_pds' && entry['id'] != '$did#atproto_pds')) {
      continue;
    }
    final endpoint = entry['serviceEndpoint'];
    if (endpoint is! String ||
        !RegExp(
          r'^https?://[^/?#@\\\s]+/?$',
          caseSensitive: false,
        ).hasMatch(endpoint)) {
      return null;
    }
    final uri = Uri.tryParse(endpoint);
    if (uri == null ||
        !(uri.isScheme('https') ||
            allowPrivateNetwork && uri.isScheme('http')) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        (!allowPrivateNetwork &&
            (uri.port != 443 || !_publicDomain(uri.host))) ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      return null;
    }
    return Uri.parse(uri.origin);
  }
  return null;
}
