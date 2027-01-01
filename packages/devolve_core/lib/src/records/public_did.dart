// AGPL-3.0-only with the client SDK additional permission in the repository LICENSE.

final _domain = RegExp(
  r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]*$',
);
final _internal = RegExp(
  r'\.(?:local|localhost|internal|arpa|onion|test|invalid)$',
);
final _plc = RegExp(r'^did:plc:[a-z2-7]{24}$');

bool _publicDomain(String host) =>
    host.length <= 253 && _domain.hasMatch(host) && !_internal.hasMatch(host);

Uri publicDidDocumentUri(String did, {Uri? plcDirectory}) {
  if (_plc.hasMatch(did)) {
    final directory = plcDirectory ?? Uri.https('plc.directory');
    final loopback = const {
      'localhost',
      '127.0.0.1',
      '::1',
    }.contains(directory.host);
    if (directory.host.isEmpty ||
        directory.userInfo.isNotEmpty ||
        directory.hasQuery ||
        directory.hasFragment ||
        !(directory.isScheme('https') ||
            directory.isScheme('http') && loopback)) {
      throw ArgumentError('Expected a secure PLC directory URL.');
    }
    return directory.replace(
      pathSegments: [...directory.pathSegments.where((s) => s.isNotEmpty), did],
    );
  }
  if (did.startsWith('did:web:') && _publicDomain(did.substring(8))) {
    return Uri.https(did.substring(8), '/.well-known/did.json');
  }
  throw FormatException('Invalid AT Protocol DID.');
}

Uri publicPdsFromDocument(String did, Object? document) {
  if (document is! Map || document['id'] != did) {
    throw const FormatException('Unexpected DID document.');
  }
  final services = document['service'];
  if (services is List) {
    for (final service in services.whereType<Map>()) {
      if (service['type'] != 'AtprotoPersonalDataServer' ||
          !{'#atproto_pds', '$did#atproto_pds'}.contains(service['id'])) {
        continue;
      }
      final raw = service['serviceEndpoint'];
      final uri = raw is String ? Uri.tryParse(raw) : null;
      if (uri != null &&
          uri.isScheme('https') &&
          _publicDomain(uri.host) &&
          uri.userInfo.isEmpty &&
          !uri.hasQuery &&
          !uri.hasFragment &&
          {'', '/'}.contains(uri.path)) {
        return Uri.parse(uri.origin);
      }
      break;
    }
  }
  throw const FormatException('Invalid public PDS endpoint.');
}
