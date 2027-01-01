import 'dart:async';
import 'dart:io';

import 'package:devolve_node/devolve_node.dart';
import 'package:devolve_node/src/authority_service.dart';
import 'package:devolve_node/src/split_store.dart';

/// Starts AppView with inline or mounted configuration and secrets.
Future<void> main(List<String> args) async {
  if (args.length == 1 && args.first == 'moderation') {
    await runModerationService(Platform.environment);
    return;
  }
  if (args.length == 1 && args.first == 'authority') {
    await runAuthorityService(Platform.environment);
    return;
  }
  if (args.isNotEmpty && args.first == 'split-store') {
    if (args.length != 3) {
      _fail('usage: node split-store <rooms.db> <new-directory>');
    }
    splitStore(args[1], args[2], Platform.environment);
    return;
  }
  for (final arg in args) {
    if (arg == '--help' || arg == '-h') {
      stdout.writeln(
        'usage: node (configure via NODE_CONFIG_FILE or NODE_CONFIG_JSON)\n'
        '       node authority|moderation\n'
        '       node split-store <rooms.db> <new-directory>',
      );
      return;
    }
    _fail('unknown argument: $arg');
  }

  final NodeConfig config;
  try {
    config = loadNodeConfig(Platform.environment);
  } on FormatException catch (e) {
    _fail('invalid AppView configuration: ${e.message}');
  }

  final NodeProcess node;
  try {
    node = await startNode(config);
  } on CredentialKeyException catch (e) {
    // Custody gate: the node refuses to run identity/world surfaces
    // that would persist guest credentials without the operator key.
    _fail(e.message);
  } on FormatException catch (e) {
    _fail('invalid runtime secret: ${e.message}');
  }
  stdout.writeln(
    'devolve-appview listening on ${config.listen.address}:${node.port} '
    '(public: ${config.publicBaseUrl})',
  );

  var stopping = false;
  Future<void> shutdown(ProcessSignal signal) async {
    if (stopping) return;
    stopping = true;
    stdout.writeln('devolve-server: $signal — draining worlds');
    await stopNode(node);
    exit(0);
  }

  ProcessSignal.sigterm.watch().listen((signal) => unawaited(shutdown(signal)));
  ProcessSignal.sigint.watch().listen((signal) => unawaited(shutdown(signal)));
}

Never _fail(String message) {
  stderr.writeln('devolve-server: $message');
  exit(1);
}
