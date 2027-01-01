import 'dart:io';

import 'package:crypto/crypto.dart';

// Called after build.dart has resolved package dependencies.
Future<void> main() async {
  final root = File.fromUri(Platform.script).parent.parent;
  final assets = Directory('${root.path}/public');
  final version = sha256.convert([
    for (final name in ['player.js', 'player-frame.js'])
      ...sha256.convert(await File('${assets.path}/$name').readAsBytes()).bytes,
  ]);
  await File('${root.path}/worker.mjs').writeAsString('''
import runtime from "./build/gateway_runtime.mjs";

export default {
  fetch(request, env) {
    return runtime.fetch(request, Object.assign(Object.create(env ?? null), { PLAYER_VERSION: "$version" }));
  }
};
''');
}
