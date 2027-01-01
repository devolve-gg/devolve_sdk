import 'dart:convert';
import 'dart:io';

import 'package:atproto_oauth_client/atproto_oauth_client.dart';

/// Generates the node's AT Protocol OAuth client key (a private EC P-256
/// JWK) and writes it to the given path. The node serves only the public
/// half at `/oauth/jwks.json`; this file stays secret.
///
/// Usage:
///   dart run tool/gen_client_jwks.dart /etc/rooms/oauth-client-jwks.json
Future<void> main(List<String> args) async {
  if (args.length != 1 || args[0].isEmpty) {
    stderr.writeln(
      'usage: dart run tool/gen_client_jwks.dart <output-path>',
    );
    exitCode = 2;
    return;
  }
  final keys = await ClientKeys.generate();
  final file = File(args[0]);
  await file.parent.create(recursive: true);
  final tmp = File('${file.path}.tmp.$pid');
  await tmp.writeAsString(
    const JsonEncoder.withIndent('  ').convert(keys.toPrivateJwk()),
    flush: true,
  );
  if (!Platform.isWindows) {
    await Process.run('chmod', ['600', tmp.path]);
  }
  await tmp.rename(file.path);
  stderr.writeln(
    'wrote ${file.path} (kid ${keys.kid})\n'
    'Keep this file secret; the node only ever serves its public half at\n'
    '/oauth/jwks.json. Losing it invalidates signed client assertions —\n'
    'generate a new one and authorization servers will pick it up via the\n'
    'served JWKS.',
  );
}
