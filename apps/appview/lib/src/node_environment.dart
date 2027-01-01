import 'dart:convert';
import 'dart:io';

import 'node_config.dart';

/// Resolves operator-selected mount paths once at AppView startup. File access
/// belongs here so NodeConfig.fromJson remains a pure schema validator.
NodeConfig loadNodeConfig(Map<String, String> env) {
  final source = env.containsKey('NODE_CONFIG_FILE')
      ? 'NODE_CONFIG_FILE'
      : 'NODE_CONFIG_JSON';
  final raw = _value(env, 'NODE_CONFIG_JSON', 'NODE_CONFIG_FILE');
  if (raw == null || raw.trim().isEmpty) {
    throw const FormatException('Set NODE_CONFIG_FILE or NODE_CONFIG_JSON.');
  }
  final json = _jsonObject(raw, source);

  void supply(
    Map<String, dynamic> target,
    String field,
    String fileVariable, {
    bool object = false,
  }) {
    if (!env.containsKey(fileVariable)) return;
    if (target[field] != null) {
      throw FormatException('Configure $field or $fileVariable, not both.');
    }
    final contents = _readFile(env, fileVariable);
    target[field] = object ? _jsonObject(contents, fileVariable) : contents;
  }

  supply(json, 'nodeSecret', 'NODE_SECRET_FILE');
  supply(json, 'apiKeys', 'NODE_API_KEYS_FILE', object: true);
  if (env.containsKey('PDS_ADMIN_PASSWORD_FILE')) {
    final ident = json['ident'];
    if (ident is! Map<String, dynamic>) {
      throw const FormatException(
        'PDS_ADMIN_PASSWORD_FILE requires an ident configuration.',
      );
    }
    supply(ident, 'serviceKey', 'PDS_ADMIN_PASSWORD_FILE');
  }
  return NodeConfig.fromJson(json);
}

/// Supplies the same values to existing runtime consumers for inline and
/// file-based deployments. Only recognized AppView secrets are read.
Map<String, String> loadRuntimeEnvironment(Map<String, String> env) {
  final result = {...env};
  for (final name in const [
    'OAUTH_CLIENT_JWKS_JSON',
    'DEVOLVE_CREDENTIALS_KEY',
    'PLAY_TICKET_SECRET',
    'WORKER_SESSION_KEY',
    'WORKER_INTERNAL_TOKEN',
    'WORKER_INTERNAL_TOKENS',
    'CHALLENGE_SECRET_KEY',
    'PUBLISHER_AUTHORITY_TOKEN',
    'OPERATOR_AUTHORITY_TOKEN',
    'ANNOUNCER_APP_PASSWORD',
    'HUB_CACHE_PURGE_TOKEN',
  ]) {
    final file = name == 'OAUTH_CLIENT_JWKS_JSON'
        ? 'OAUTH_CLIENT_JWKS_FILE'
        : '${name}_FILE';
    if (env.containsKey(file)) result[name] = _value(env, name, file)!;
  }
  return result;
}

String? _value(Map<String, String> env, String name, String file) {
  if (!env.containsKey(file)) return env[name];
  if (env.containsKey(name)) {
    throw FormatException('Configure $name or $file, not both.');
  }
  return _readFile(env, file);
}

String _readFile(Map<String, String> env, String name) {
  final path = env[name]!;
  if (path.isEmpty) throw FormatException('$name requires a file path.');
  final String contents;
  try {
    contents = File(path).readAsStringSync();
  } on IOException {
    throw FormatException('Cannot read the file specified by $name.');
  } on FormatException {
    throw FormatException('The file specified by $name must be UTF-8.');
  }
  if (contents.trim().isEmpty) {
    throw FormatException('The file specified by $name is empty.');
  }
  // Shell-generated secrets commonly end in a newline. Preserve other
  // whitespace, particularly in PDS passwords and existing signing secrets.
  return contents.replaceFirst(RegExp(r'\r?\n$'), '');
}

Map<String, dynamic> _jsonObject(String raw, String source) {
  final Object? parsed;
  try {
    parsed = jsonDecode(raw);
  } on FormatException {
    throw FormatException('$source must contain valid JSON.');
  }
  if (parsed is! Map<String, dynamic>) {
    throw FormatException('$source must contain a JSON object.');
  }
  return parsed;
}

Map<String, String> loadAuthorityEnvironment(Map<String, String> env) {
  return {
    ...env,
    for (final name in const [
      'AUTHORITY_CREDENTIALS_KEY',
      'AUTHORITY_MODERATION_TOKEN',
      'WORKER_HTTP_SCOPES',
      'PUBLISHER_AUTHORITY_TOKEN',
      'OPERATOR_AUTHORITY_TOKEN',
      'PDS_ADMIN_PASSWORD',
      'WORKER_INTERNAL_TOKEN',
      'WORKER_INTERNAL_TOKENS',
      'DEVOLVE_CREDENTIALS_KEY',
    ])
      if (env.containsKey('${name}_FILE'))
        name: _value(env, name, '${name}_FILE')!,
  };
}
