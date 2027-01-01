import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:crypto/crypto.dart';
import 'package:web/web.dart' as web;

import '../lib/src/delivery.dart';
import '../lib/src/devolve_hosting.dart';
import '../lib/src/gateway.dart';
import '../lib/src/node_host.dart';
import '../lib/src/node_release_cache.dart';

@JS('__devolveModule')
external set _module(JSFunction value);

@JS('Object.assign')
external JSObject _assign(JSObject target, JSObject source);

extension type _Compression(JSObject _) implements JSObject {
  external JSUint8Array encode(String coding, JSUint8Array bytes);
  external web.ReadableStream compress(
    String coding,
    web.ReadableStream stream,
  );
}

// Compress only public files, after verification. Preserve identity encoding
// for byte ranges, tiny responses and formats that already have compression.
Future<web.Response> _serve(
  Gateway gateway,
  _Compression compressor,
  web.Request request,
) async {
  final response = await gateway.fetch(request);
  final type = response.headers.get('Content-Type')?.split(';').first;
  if (response.status != 200 ||
      !Uri.parse(request.url).path.contains('/files/') ||
      (int.tryParse(response.headers.get('Content-Length') ?? '') ?? 0) <
          1024 ||
      !(type?.startsWith('text/') == true ||
          const {
            'image/svg+xml',
            'application/wasm',
            'application/json',
            'application/manifest+json',
            'model/gltf+json',
          }.contains(type))) {
    return response;
  }
  final coding = contentCoding(request.headers.get('Accept-Encoding'));
  response.headers.set('Vary', 'Accept-Encoding');
  if (coding == null) return response;
  final headers = web.Headers(response.headers)
    ..set('Content-Encoding', coding)
    ..delete('Content-Length');
  if (response.body == null)
    return web.Response(null, web.ResponseInit(headers: headers));
  final etag = headers.get('ETag');
  // Keep small variants in the existing bounded LRU, shared across releases.
  // Stream larger responses without holding an extra copy in memory.
  if (etag != null &&
      int.parse(response.headers.get('Content-Length')!) <= 256 * 1024) {
    final key = 'encoded/$coding/$etag';
    final hit = await gateway.cache.get(key);
    if (hit != null) {
      await response.body!.cancel().toDart;
      headers.set('Content-Length', hit.headers.get('Content-Length')!);
      return web.Response(hit.body, web.ResponseInit(headers: headers));
    }
    final encoded = await readBody(
      compressor.compress(coding, response.body!),
      512 * 1024,
    );
    await gateway.cache.put(key, encoded, const Duration(days: 365));
    headers.set('Content-Length', '${encoded.length}');
    return web.Response(encoded.toJS, web.ResponseInit(headers: headers));
  }
  return web.Response(
    compressor.compress(coding, response.body!),
    web.ResponseInit(headers: headers),
  );
}

/// Read-only Node HTTP host for `apps/game_cdn`.
NodeServer _host(
  NodeHost node,
  NodeBlobIO io,
  String root,
  HostEnv settings,
  JSFunction? supplied,
) {
  Uri requiredOrigin(String name) {
    final url = httpsOrigin(settings.text(name));
    if (url == null) throw StateError('Configure $name as an HTTPS origin.');
    return url;
  }

  final gateway = requiredOrigin('GAME_ORIGIN').origin;
  final publisher = requiredOrigin('PUBLISHER_ORIGIN').origin;
  final appview = requiredOrigin('APPVIEW_ORIGIN');
  if (appview.port != 443) {
    throw StateError('APPVIEW_ORIGIN must use HTTPS on port 443.');
  }
  if (gateway == publisher) {
    throw StateError('Use a separate origin for uploaded games.');
  }
  final player = {
    for (final path in ['/player.js', '/player-frame.js'])
      path: node.readFileSync(node.resolve(root, 'public$path')),
  };
  final compressor = _Compression(io);
  final version = sha256.convert([
    for (final bytes in player.values) ...sha256.convert(bytes.toDart).bytes,
  ]).toString();
  final variants = {
    for (final file in player.entries)
      file.key: {
        'identity': file.value,
        for (final coding in ['br', 'gzip'])
          coding: compressor.encode(coding, file.value),
      },
  };
  final assets = JSObject()
    ..['fetch'] = ((web.Request request) => hostPromise(() async {
      final url = Uri.parse(request.url);
      final coding = contentCoding(request.headers.get('Accept-Encoding'));
      final bytes = variants[url.path]![coding ?? 'identity']!;
      return web.Response(
        request.method == 'HEAD' ? null : bytes,
        responseOptions(200, {
          'Content-Type': 'text/javascript',
          'X-Content-Type-Options': 'nosniff',
          'Vary': 'Accept-Encoding',
          if (coding != null) 'Content-Encoding': coding,
          'Content-Length': '${bytes.toDart.length}',
          'Cache-Control': url.query == 'v=$version'
              ? 'public, max-age=31536000, immutable'
              : 'no-cache',
        }),
      );
    })).toJS;
  final env = HostEnv(
    _assign(JSObject(), settings)
      ..['PUBLISHER_ORIGIN'] = publisher.toJS
      ..['APPVIEW_ORIGIN'] = appview.origin.toJS
      ..['PUBLIC_FETCH'] = supplied ?? node.publicFetch
      ..['PLAYER_VERSION'] = version.toJS
      ..['PLAYER_ASSETS'] = assets,
  );
  final cache = NodeReleaseCache(node, io);
  final gatewayHandler = Gateway(env, cache);
  final server = serveNode(
    node,
    gateway,
    (req, url) => _serve(gatewayHandler, compressor, req),
    errorStatus: 502,
    maxRequests: 64,
  );
  server.once('close', (() => unawaited(cache.close())).toJS);
  return server;
}

void main() {
  _module =
      ((NodeHost node, String root, NodeBlobIO io) =>
              ((HostEnv settings, [JSFunction? fetch]) => _host(
                node,
                io,
                root,
                settings,
                fetch,
              )).toJS)
          .toJS;
}
