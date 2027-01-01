import 'dart:js_interop';

import 'package:web/web.dart' as web;

import '../lib/src/devolve_hosting.dart';
import '../lib/src/edge_release_cache.dart';
import '../lib/src/gateway.dart';

@JS('__devolveModule')
external set _module(JSObject value);

@JSExport()
class _Runtime {
  final _downloads = EdgeDownloads();
  JSPromise<web.Response> fetch(web.Request request, HostEnv env) =>
      hostPromise(() => Gateway(env, _downloads.cacheFor(env)).fetch(request));
}

void main() => _module = createJSInteropWrapper(_Runtime());
