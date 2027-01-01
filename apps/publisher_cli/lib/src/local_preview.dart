import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:devolve_publishing/release_content_type.dart';

import 'build_folder.dart';
import 'failure.dart';

/// Only serve the in-memory files that passed the publishing checks. No
/// request path is ever passed to the filesystem.
final class LocalPreview {
  LocalPreview._(this._server, this._root, this._build, this._token);

  final HttpServer _server;
  final String _root, _token;
  ReleaseBuild _build;
  Future<void>? _refreshing;

  Uri get url => Uri.http('127.0.0.1:${_server.port}', '/$_token/');
  String get entry => _build.entry;
  List<String> get services => _build.services;

  static Future<LocalPreview> start(String folder, {int port = 0}) async {
    final initial = await readBuild(folder);
    final random = Random.secure();
    final token = base64Url.encode(
      List.generate(18, (_) => random.nextInt(256)),
    );
    final HttpServer server;
    try {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    } on SocketException {
      throw const CliFailure(
        'network',
        'Cannot bind the local preview. Try --port 0 to choose a free port.',
      );
    }
    final preview = LocalPreview._(server, initial.root, initial.build, token);
    server.listen(preview._handle);
    return preview;
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _refresh() async {
    try {
      _build = (await readBuild(_root)).build;
    } finally {
      _refreshing = null;
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      response.headers
        ..set('Cache-Control', 'no-store')
        ..set('X-Content-Type-Options', 'nosniff')
        ..set('Referrer-Policy', 'no-referrer')
        ..set('Cross-Origin-Opener-Policy', 'same-origin')
        ..set('Cross-Origin-Embedder-Policy', 'require-corp')
        ..set(
          'Content-Security-Policy',
          "sandbox allow-scripts allow-pointer-lock allow-downloads; frame-ancestors 'none'; object-src 'none'; form-action 'none'",
        );
      if (request.headers['host']?.length != 1 ||
          request.headers.value('host') != url.authority ||
          request.headers['service-worker'] != null) {
        response.statusCode = HttpStatus.forbidden;
        return;
      }
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.headers.set('Allow', 'GET, HEAD');
        response.statusCode = HttpStatus.methodNotAllowed;
        return;
      }
      // Browsers look for this at the origin root, outside the build URL.
      if (request.uri.path == '/favicon.ico') {
        response.headers.set('Cross-Origin-Resource-Policy', 'cross-origin');
        response.statusCode = HttpStatus.noContent;
        return;
      }
      final parts = request.uri.pathSegments;
      if (parts.isEmpty ||
          parts.first != _token ||
          parts.any((part) => part.contains('/'))) {
        response.statusCode = HttpStatus.notFound;
        return;
      }
      final path = parts.skip(1).join('/');
      final wasEntry = path == entry;
      if (request.method == 'GET' &&
          (wasEntry || _build.pages.contains(path))) {
        try {
          await (_refreshing ??= _refresh());
        } catch (error) {
          response.statusCode = HttpStatus.unprocessableEntity;
          response.headers.contentType = ContentType.text;
          response.write(
            'Cannot reload the build. ${CliFailure.from(error).message}\nFix the build and refresh.',
          );
          return;
        }
      }
      if (path.isEmpty || (wasEntry && path != entry)) {
        response.statusCode = HttpStatus.found;
        response.headers.set('Location', url.resolve(entry).toString());
        return;
      }
      final bytes = _build.files[path];
      if (bytes == null) {
        response.statusCode = HttpStatus.notFound;
        return;
      }
      // The sandboxed page has an opaque origin. The random URL prefix is
      // required for every asset, including module scripts and Wasm fetches.
      response.headers
        ..set('Access-Control-Allow-Origin', '*')
        ..set('Cross-Origin-Resource-Policy', 'cross-origin')
        ..set('Content-Type', releaseContentType(path));
      response.contentLength = bytes.length;
      if (request.method == 'GET') response.add(bytes);
    } on FormatException {
      response.statusCode = HttpStatus.badRequest;
    } on HttpException {
      // Browsers can abandon a request when the developer refreshes.
    } on SocketException {
      // The tab or server closed.
    } finally {
      try {
        await response.close();
      } on IOException {
        // A disconnected browser has no remaining response to receive.
      }
    }
  }
}
