import 'dart:js_interop';

import 'package:web/web.dart' as web;

import 'devolve_hosting.dart';

bool workerEnabled(HostEnv env) =>
    httpsOrigin(env.text('WORKER_EXECUTOR_URL')) != null;
bool worldWorkerEnabled(HostEnv env) =>
    workerEnabled(env) &&
    httpsOrigin(
          env.text('WORKER_SESSION_URL') ?? env.text('WORKER_EXECUTOR_URL'),
        ) !=
        null;

Future<bool> validateBuild(
  HostEnv env,
  String did,
  String key,
  String cid,
  JSFunction? transport,
) async {
  final origin = httpsOrigin(env.text('WORKER_EXECUTOR_URL'));
  if (origin == null) return false;
  final url = origin
      .resolve('/v1/build-readiness')
      .replace(queryParameters: {'did': did, 'key': key, 'cid': cid});
  final response = await fetchUsing(
    url,
    web.RequestInit(redirect: 'error', signal: web.AbortSignal.timeout(15000)),
    transport,
  );
  await response.body?.cancel().toDart;
  return response.ok;
}
