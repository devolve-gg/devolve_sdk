#!/usr/bin/env dart

/// Checks package dependency direction and portable SDK imports.
library;

import 'dart:io';

const devolvePackages = {
  'devolve_animation': ['devolve_core', 'devolve_realtime'],
  'devolve_atproto': <String>[],
  'devolve_credentials': <String>[],
  'devolve_core': ['devolve_atproto', 'devolve_realtime'],
  'devolve_oauth': ['devolve_atproto'],
  'devolve_publishing': ['devolve_atproto'],
  'devolve_worlds': <String>[],
  'devolve_realtime': ['devolve_worlds'],
  'physics_react3d': ['devolve_publishing', 'devolve_realtime'],
  'devolve_typescript_sdk_generator': [
    'devolve_animation',
    'devolve_core',
    'devolve_realtime',
  ],
};

const applications = {
  'apps/publisher_cli': [
    'devolve_atproto',
    'devolve_credentials',
    'devolve_oauth',
    'devolve_publishing',
    'devolve_worlds',
  ],
  'apps/operator_cli': [
    'devolve_credentials',
    'devolve_oauth',
    'devolve_publishing',
  ],
  'apps/appview': [
    'devolve_atproto',
    'devolve_oauth',
    'devolve_publishing',
    'devolve_worlds',
  ],
  'apps/multiplayer_runtime': [
    'devolve_publishing',
    'devolve_realtime',
    'physics_react3d',
  ],
  'apps/game_cdn': ['devolve_atproto', 'devolve_core', 'devolve_publishing'],
};

final problems = <String>[];

void main() {
  final devolveNames = {
    ...devolvePackages.keys,
    'devolve_publisher_cli',
    'devolve_operator_cli',
    'devolve_multiplayer_runtime',
    'devolve_game_cdn',
    'devolve_node',
    'games_hub_example',
  };
  final consumers = {
    for (final entry in devolvePackages.entries)
      'packages/${entry.key}': entry.value,
    ...applications,
  };
  for (final entry in consumers.entries) {
    final pubspec = File('${entry.key}/pubspec.yaml');
    if (!pubspec.existsSync()) {
      problems.add('${pubspec.path} is missing');
      continue;
    }
    final deps = _dependencies(pubspec.path);
    final allowed = entry.value.toSet();
    final missing = allowed.difference(deps.toSet());
    if (missing.isNotEmpty) {
      problems.add(
        '${entry.key} is missing these dependencies: ${missing.join(', ')}',
      );
    }
    for (final dep in deps.where(devolveNames.contains)) {
      if (entry.key.endsWith('/$dep')) {
        problems.add('${entry.key} depends on itself');
      } else if (!allowed.contains(dep)) {
        problems.add(
          '${entry.key} depends on $dep; '
          'allowed Devolve dependencies: '
          '${allowed.isEmpty ? ['(none)'] : allowed.toList()}',
        );
      }
    }
  }

  // Browser compilation also checks the transitive graph of conditional exports.
  final nativeImport = RegExp(
    r"""^\s*(import|export)\s+['"]dart:(io|ffi)['"]""",
    multiLine: true,
  );
  // OAuth follows the same native/web split as the websocket transport.
  // Both entry points are also compiled by the browser smoke test.
  const identity = 'packages/devolve_core/lib/src/identity';
  final oauth = File('$identity/player_oauth.dart')
      .readAsStringSync()
      .replaceAll(RegExp(r'\s+'), ' ');
  for (final directive in ['import', 'export']) {
    if (!oauth.contains(
      "$directive 'oauth_browser_native.dart' "
      "if (dart.library.js_interop) 'oauth_browser_web.dart'",
    )) {
      problems.add('player_oauth.dart needs a browser-safe $directive');
    }
  }
  for (final root in [
    'packages/devolve_animation/lib',
    'packages/devolve_core/lib',
    'packages/devolve_realtime/lib/src/client',
    'packages/devolve_worlds/lib',
  ]) {
    for (final file in Directory(
      root,
    ).listSync(recursive: true).whereType<File>()) {
      final path = file.path.replaceAll(Platform.pathSeparator, '/');
      if (!path.endsWith('.dart') ||
          path ==
              'packages/devolve_realtime/lib/src/client/websocket_io.dart' ||
          path ==
              'packages/devolve_core/lib/src/identity/guest_account_store_file.dart')
        continue;
      var source = file.readAsStringSync();
      if (path == '$identity/oauth_browser_native.dart') {
        source = source.replaceFirst("import 'dart:io';", '');
      }
      if (nativeImport.hasMatch(source)) {
        problems.add('$path imports a native library in the portable SDK');
      }
    }
  }

  for (final name in ['devolve_atproto', 'devolve_publishing']) {
    final publishingLib = Directory('packages/$name/lib');
    final platform = RegExp(
      r'''^\s*(?:import|export)\s+['"]dart:(?:io|ffi|html|js(?:_interop(?:_unsafe)?)?)['"]''',
      multiLine: true,
    );
    for (final file
        in publishingLib.listSync(recursive: true).whereType<File>()) {
      if (file.path.endsWith('.dart') &&
          platform.hasMatch(file.readAsStringSync())) {
        problems.add(
          '${file.path} imports a platform library in the shared publishing SDK',
        );
      }
    }
  }

  if (problems.isNotEmpty) {
    stderr.writeln('dependency check FAILED:');
    for (final problem in problems) {
      stderr.writeln('  - $problem');
    }
    exit(1);
  }
  stdout.writeln(
    'Dependency check passed. The publishing SDK and AT Protocol library are browser-safe.',
  );
}

/// Names of direct runtime dependencies in [pubspecPath].
List<String> _dependencies(String pubspecPath) {
  final lines = File(pubspecPath).readAsLinesSync();
  final deps = <String>[];
  var inDeps = false;
  for (final line in lines) {
    if (RegExp(r'^dependencies:\s*$').hasMatch(line)) {
      inDeps = true;
      continue;
    }
    if (RegExp(r'^\S').hasMatch(line)) inDeps = false;
    if (!inDeps) continue;
    final match = RegExp(r'^  ([A-Za-z0-9_]+):(?:\s.*)?$').firstMatch(line);
    if (match != null) deps.add(match.group(1)!);
  }
  return deps;
}
