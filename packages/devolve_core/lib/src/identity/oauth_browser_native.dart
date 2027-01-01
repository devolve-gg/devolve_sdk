import 'dart:async';
import 'dart:io';

void receivePlayerOAuthReturn() {}

Uri? hostedAppView() => null;

final class OAuthBrowser {
  OAuthBrowser._(this._server);
  final HttpServer _server;

  Uri get returnTo => Uri(
    scheme: 'http',
    host: '127.0.0.1',
    port: _server.port,
    path: '/oauth/callback',
  );

  Future<String>? get hostedResult => null;

  static Future<OAuthBrowser> open(
    String id,
    Uri appView,
    String handle,
    String challenge,
  ) async {
    if (!(Platform.isMacOS || Platform.isLinux || Platform.isWindows)) {
      throw UnsupportedError('Configure a platform OAuth handler on mobile.');
    }
    return OAuthBrowser._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
  }

  Future<String> authorize(Uri url, String flow, Duration timeout) async {
    final code = Completer<String>();
    _server.listen((request) async {
      final param = request.uri.queryParameters['devolveOAuth'];
      final valid =
          request.method == 'GET' &&
          request.uri.path == returnTo.path &&
          request.headers.value(HttpHeaders.hostHeader) == returnTo.authority &&
          param != null &&
          param.startsWith('$flow.') &&
          RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(param.split('.').last);
      request.response
        ..statusCode = valid ? 200 : 400
        ..headers.contentType = ContentType.text
        ..headers.set('Cache-Control', 'no-store')
        ..write(
          valid
              ? 'Return to the game to continue.'
              : 'Invalid sign-in callback.',
        );
      await request.response.close();
      if (valid && !code.isCompleted) code.complete(param.split('.').last);
    });
    final opener = Platform.isMacOS
        ? 'open'
        : Platform.isWindows
        ? 'rundll32.exe'
        : 'xdg-open';
    final args = [
      if (Platform.isWindows) 'url.dll,FileProtocolHandler',
      url.toString(),
    ];
    final result = await Process.run(opener, args);
    if (result.exitCode != 0)
      throw StateError('Could not open the sign-in browser.');
    return code.future.timeout(timeout);
  }

  Future<void> close() async {
    await _server.close(force: true);
  }
}
