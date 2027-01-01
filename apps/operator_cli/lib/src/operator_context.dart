import 'dart:convert';
import 'dart:io';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:path/path.dart' as path;

class OperatorContext {
  OperatorContext(
    this.name,
    this.origins,
    this.config, {
    required this.stateDirectory,
  });

  final Directory stateDirectory;

  final String name;
  final Map<String, Uri> origins;
  final Json config;

  Uri get gateway => origins['gateway']!;
  Uri get node =>
      origins['node'] ??
      (throw const PublishingException(
        'Configure the node origin in your operator context.',
      ));

  Map<String, String> get label => {'context': name, 'gateway': gateway.origin};

  static final _contextName = RegExp(
    r'^[a-z0-9][a-z0-9_-]{0,50}$',
    caseSensitive: false,
  );

  static Future<OperatorContext> load(
    String? selected,
    String? file, {
    Map<String, String>? environment,
  }) async {
    if (selected == null || selected.isEmpty) {
      throw const FormatException(
        'Supply an explicit --context for operator commands.',
      );
    }
    if (!_contextName.hasMatch(selected)) {
      throw const FormatException('Invalid context name.');
    }
    final env = environment ?? Platform.environment;
    final home = path.absolute(
      env['DEVOLVE_OPERATOR_CONFIG_DIR'] ??
          path.join(
            env['HOME'] ?? env['USERPROFILE'] ?? Directory.current.path,
            '.config',
            'devolve',
          ),
    );
    final configFile = File(file ?? path.join(home, 'operator.json'));
    if (!await configFile.exists()) {
      throw FormatException('Operator config not found at ${configFile.path}.');
    }
    if (!Platform.isWindows) {
      final stat = await configFile.stat();
      if ((stat.mode & 0x3f) != 0) {
        throw FormatException(
          'Restrict ${configFile.path} to your account (chmod 600).',
        );
      }
    }
    final config = object(jsonDecode(await configFile.readAsString()));
    final contexts = config['contexts'];
    final selectedConfig = contexts is Json ? contexts[selected] : null;
    if (selectedConfig == null) {
      throw FormatException('Unknown operator context $selected.');
    }
    final connection = object(selectedConfig);
    final origins = <String, Uri>{};
    for (final key in ['gateway', 'publisher', 'node', 'executor', 'pds']) {
      final input = connection[key];
      if (input != null) origins[key] = _origin(input as String, key);
    }
    if (!origins.containsKey('gateway')) {
      throw const FormatException('The operator context requires a gateway.');
    }
    return OperatorContext(
      selected,
      origins,
      connection,
      stateDirectory: Directory(path.join(home, 'operator-sessions')),
    );
  }
}

Uri _origin(String input, String key) {
  final uri = Uri.parse(input);
  final loopback =
      uri.scheme == 'http' &&
      {'127.0.0.1', '::1', 'localhost'}.contains(uri.host);
  if (uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      (uri.path.isNotEmpty && uri.path != '/') ||
      (uri.scheme != 'https' && !loopback)) {
    throw FormatException(
      'Use an HTTPS origin for $key (loopback HTTP is available for local testing).',
    );
  }
  return Uri.parse(uri.origin);
}
