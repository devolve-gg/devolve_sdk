import 'dart:async';
import 'dart:io';

import 'package:devolve_multiplayer_runtime/multiplayer_runtime.dart';

Future<void> main() async {
  final env = Map<String, String>.of(Platform.environment);
  if (env['WORKER_ALLOW_PRIVATE_NETWORK'] != 'true' &&
      !env.containsKey('WORKER_PRODUCTION')) {
    env['WORKER_PRODUCTION'] = 'true';
  }
  final runtime = MultiplayerRuntime(env);
  final ports = await runtime.start(
    InternetAddress(env['WORKER_BIND_ADDRESS'] ?? '0.0.0.0'),
    int.parse(env['WORKER_PORT'] ?? '8080'),
    int.parse(env['WORKER_ROOM_PORT'] ?? '8081'),
    executorAddress: InternetAddress(
      env['WORKER_EXECUTOR_BIND_ADDRESS'] ?? '127.0.0.1',
    ),
  );
  stdout.writeln(
    '{"executorPort":${ports.executor},"roomPort":${ports.worlds}}',
  );
  final stopped = Completer<void>();
  void stop(ProcessSignal _) {
    if (!stopped.isCompleted) stopped.complete();
  }

  final interrupt = ProcessSignal.sigint.watch().listen(stop);
  final terminate = Platform.isWindows
      ? null
      : ProcessSignal.sigterm.watch().listen(stop);
  await stopped.future;
  await interrupt.cancel();
  await terminate?.cancel();
  await runtime.close();
}
