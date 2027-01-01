typedef HttpRule = Map<String, dynamic>;

const defaultWorkerSecretDailyLimit = 1000;
const maxWorkerSecretDailyLimit = 86400;

bool validWorkerSecretName(Object? value) =>
    value is String && RegExp(r'^[a-z][a-z0-9_-]{0,39}$').hasMatch(value);

/// Canonical form is also the destination approval stored with a secret.
HttpRule workerHttpRule(Object? raw) {
  Never invalid() => throw const FormatException('Invalid worker HTTP rule.');
  if (raw is! Map ||
      raw.keys.any(
        (k) => !{'module', 'method', 'url', 'auth', 'responsePath'}.contains(k),
      )) {
    invalid();
  }
  final module = raw['module'], method = raw['method'], url = raw['url'];
  if (module is! String ||
      !module.endsWith('.wasm') ||
      module.length > 220 ||
      !{'GET', 'POST', 'PUT'}.contains(method) ||
      url is! String ||
      url.length > 2048) {
    invalid();
  }
  final uri = Uri.tryParse(url);
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.port != 443 ||
      uri.userInfo.isNotEmpty ||
      !RegExp(r'^https://[a-z0-9.-]+/').hasMatch(url) ||
      !RegExp(r'^[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z]{2,63}$').hasMatch(uri.host) ||
      uri.host.endsWith('.localhost') ||
      uri.hasFragment ||
      uri.toString() != url ||
      RegExp(r'[^!-~]|[\\*]').hasMatch(url)) {
    invalid();
  }
  final auth = raw['auth'];
  HttpRule? binding;
  if (raw.containsKey('auth')) {
    if (auth is! Map ||
        auth.keys.any((k) => !{'header', 'scheme', 'secret'}.contains(k))) {
      invalid();
    }
    final secret = auth['secret'],
        header = auth['header'],
        scheme = auth['scheme'];
    if (!validWorkerSecretName(secret) ||
        header is! String ||
        !{
          'authorization',
          'x-api-key',
          'api-key',
        }.contains(header.toLowerCase()) ||
        (auth.containsKey('scheme') &&
            (scheme is! String ||
                !RegExp(r'^[A-Za-z][A-Za-z0-9_-]{0,39}$').hasMatch(scheme)))) {
      invalid();
    }
    binding = {
      'header': header.toLowerCase(),
      'scheme': ?scheme,
      'secret': secret,
    };
  }
  final path = raw['responsePath'];
  if (raw.containsKey('responsePath') &&
      (binding == null ||
          path is! String ||
          path.length > 256 ||
          !RegExp(r'^(/[a-zA-Z0-9_-]+){1,8}$').hasMatch(path))) {
    invalid();
  }
  return {
    'module': module,
    'method': method,
    'url': url,
    'auth': ?binding,
    'responsePath': ?path,
  };
}

List<HttpRule> workerHttpRules(Object? raw, Set<String> modules) {
  if (raw is! List || raw.isEmpty || raw.length > 32) {
    throw const FormatException('Expected 1–32 worker HTTP rules.');
  }
  final seen = <(String, String, String)>{};
  final rules = raw.map(workerHttpRule).toList();
  for (final r in rules) {
    if (!modules.contains(r['module']) ||
        !seen.add((r['module'], r['method'], r['url']))) {
      throw const FormatException(
        'Unknown module or duplicate worker HTTP destination.',
      );
    }
  }
  rules.sort((a, b) {
    for (final key in ['module', 'method', 'url']) {
      final cmp = (a[key] as String).compareTo(b[key]);
      if (cmp != 0) return cmp;
    }
    return 0;
  });
  return rules;
}
