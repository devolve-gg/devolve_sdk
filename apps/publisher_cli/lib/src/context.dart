import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;

import 'package:devolve_publishing/devolve_publishing.dart';

import 'default_host.dart';

// Suggested only after the publisher's own PDS reaches its blob limit.
const defaultBundlePds = 'pds.devolve.gg';

const _officialOrigins = {
  'appview': defaultApiOrigin,
  'gateway': defaultGameOrigin,
  'realtime': 'https://realtime.devolve.gg',
  'publisher': defaultPublisherOrigin,
  'storagePds': 'https://$defaultBundlePds',
};

Uri bundlePdsOrigin(String input) {
  final value = input.trim();
  return _origin(
    value.contains('://') ? value : 'https://$value',
    'bundle PDS',
  );
}

String pdsLabel(Uri pds) => pds.isScheme('https') ? pds.authority : pds.origin;

class Context {
  Context(this.name, this.home, this.origins, {Uri? host})
    : host = host ?? origins['gateway']!;
  final Uri host;
  final String name, home;
  final Map<String, Uri> origins;

  Uri get gateway => origins['gateway']!;
  Uri get realtime =>
      origins['realtime'] ??
      (gateway.origin == defaultGameOrigin
          ? Uri.https('realtime.devolve.gg')
          : gateway);
  Uri get publisher => origins['publisher']!;
  Uri get appview => origins['appview'] ?? publisher;
  Uri? get linkedPds =>
      origins['storagePds'] ??
      (name == 'devolve' ? Uri.https(defaultBundlePds) : null);
  Uri get suggestedPds => linkedPds ?? Uri.https(defaultBundlePds);
  Map<String, String> get label => {
    'host': host.origin,
    'gateway': gateway.origin,
  };

  static String get configHome => path.absolute(
    Platform.environment['DEVOLVE_CONFIG_DIR'] ??
        path.join(
          Platform.environment['HOME'] ??
              Platform.environment['USERPROFILE'] ??
              Directory.current.path,
          '.config',
          'devolve',
        ),
  );

  static File _file(String? file) =>
      File(file ?? path.join(configHome, 'config.json'));

  static Future<Json> _read(File file) async {
    if (!await file.exists()) return {};
    final value = jsonDecode(await file.readAsString());
    if (value is! Json)
      throw const FormatException('Invalid publisher CLI config.');
    return value;
  }

  static Map<String, Uri> _origins(Json value) {
    final origins = <String, Uri>{};
    for (final key in [
      'gateway',
      'publisher',
      'appview',
      'storagePds',
      'realtime',
    ]) {
      final input = value[key];
      if (input != null) {
        origins[key] = _origin(input, key);
      }
    }
    if (!origins.containsKey('gateway') || !origins.containsKey('publisher')) {
      throw const FormatException(
        'The installation must advertise gateway and publisher origins.',
      );
    }
    return origins;
  }

  static Context? _legacy(Json contexts, String name) {
    if (!RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_-]{0,50}$').hasMatch(name))
      return null;
    final value =
        contexts[name] ??
        (name == 'devolve' ? _envDefaultContext(Platform.environment) : null);
    if (value is! Json ||
        value['gateway'] == null ||
        value['publisher'] == null)
      return null;
    return Context(name, configHome, _origins(value));
  }

  static Context _selected(Json config) {
    final host = _origin(config['host'], 'host');
    final origins = _origins(object(config['origins']));
    // Reuse an old installation's sessions and previews only for the same host.
    final contexts = object(config['contexts'] ?? <String, dynamic>{});
    final legacyNames = {
      if (config['defaultContext'] is String)
        config['defaultContext'] as String,
      ...contexts.keys,
      'devolve',
    };
    for (final name in legacyNames) {
      final previous = _legacy(contexts, name);
      if (previous == null ||
          (previous.gateway != host &&
              !(host.origin == defaultApiOrigin && previous.appview == host))) {
        continue;
      }
      final candidate = Context(name, configHome, origins, host: host);
      if (previous.publisher == candidate.publisher &&
          previous.gateway == candidate.gateway &&
          previous.appview == candidate.appview &&
          previous.linkedPds == candidate.linkedPds) {
        return candidate;
      }
    }
    final id = hashJson([
      host.origin,
      for (final key in ['gateway', 'publisher', 'appview', 'storagePds'])
        origins[key]?.origin,
    ]);
    return Context(id, configHome, origins, host: host);
  }

  static Future<Context?> load(
    String? file, {
    bool standaloneAgent = false,
  }) async {
    final config = await _read(_file(file));
    if (config.containsKey('host')) return _selected(config);
    final contexts = object(config['contexts'] ?? <String, dynamic>{});
    final name =
        config['defaultContext'] ??
        (contexts.length == 1 ? contexts.keys.single : null);
    if (name is String) {
      final previous = _legacy(contexts, name);
      if (previous != null) return previous;
    }
    if (name != null || contexts.isNotEmpty) {
      throw const FormatException(
        'Choose an installation with devolve set-host URL.',
      );
    }
    if (standaloneAgent) return null;
    return _selected({
      ...config,
      'host': defaultApiOrigin,
      'origins': _officialOrigins,
    });
  }

  static Future<Context> setHost(
    String input,
    String? file,
    http.Client client,
  ) async {
    final host = _origin(input, 'host');
    final target = _file(file);
    final config = await _read(target);
    config['host'] = host.origin;
    config['origins'] = host.origin == defaultApiOrigin
        ? _officialOrigins
        : await _discover(host, client);
    final selected = _selected(config);
    await target.parent.create(recursive: true);
    final staging = await target.parent.createTemp('.set-host-');
    try {
      final temp = File(path.join(staging.path, 'config.json'));
      await temp.writeAsString(jsonEncode(config), flush: true);
      if (!Platform.isWindows) {
        final mode = await Process.run('chmod', ['600', temp.path]);
        if (mode.exitCode != 0)
          throw StateError('Could not secure the publisher CLI config.');
      }
      await temp.rename(target.path);
    } finally {
      await staging.delete(recursive: true);
    }
    return selected;
  }

  static Future<Json> _discover(Uri host, http.Client client) async {
    final document = await hostServices(client, host, []);
    if (document['version'] != 1 || document['origins'] is! Json) {
      throw const FormatException(
        'The host must advertise its publisher CLI endpoints at /.well-known/devolve-hosting.',
      );
    }
    final origins = _origins(object(document['origins']));
    if (host.isScheme('https') &&
        origins.values.any((uri) => !uri.isScheme('https'))) {
      throw const FormatException(
        'An HTTPS host must advertise HTTPS service origins.',
      );
    }
    return origins.map((key, uri) => MapEntry(key, uri.origin));
  }
}

Json _envDefaultContext(Map<String, String> env) {
  const buildGateway = String.fromEnvironment('GAME_ORIGIN');
  const buildPublisher = String.fromEnvironment('PUBLISHER_ORIGIN');
  const buildAppView = String.fromEnvironment('APPVIEW_ORIGIN');
  const buildRealtime = String.fromEnvironment('REALTIME_ORIGIN');
  final gateway = env['GAME_ORIGIN'] ?? buildGateway;
  final publisher = env['PUBLISHER_ORIGIN'] ?? buildPublisher;
  final appview = env['APPVIEW_ORIGIN'] ?? buildAppView;
  final realtime = env['REALTIME_ORIGIN'] ?? buildRealtime;
  return {
    if (gateway.isNotEmpty) 'gateway': gateway,
    if (publisher.isNotEmpty) 'publisher': publisher,
    if (appview.isNotEmpty) 'appview': appview,
    if (realtime.isNotEmpty) 'realtime': realtime,
  };
}

Uri _origin(Object? input, String key) {
  if (input is! String) throw FormatException('Invalid $key origin.');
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
