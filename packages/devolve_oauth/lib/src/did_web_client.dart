import 'dart:async';
import 'dart:io';

import 'package:atproto_identity/atproto_identity.dart' show IdentityException;
import 'package:atproto_oauth_client/http_utils.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// Fetches public HTTPS DID documents. Socket connections use validated
/// addresses, and each redirect is checked before sending a request.
final class DidWebClient {
  DidWebClient({
    http.Client? client,
    this.maxResponseBytes = 256 * 1024,
    this.timeout = const Duration(seconds: 15),
  }) : _client = client ?? _newPinnedClient();

  final http.Client _client;
  final int maxResponseBytes;
  final Duration timeout;

  static http.Client _newPinnedClient() => IOClient(
    HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..connectionFactory = _connectWeb
      ..findProxy = (_) => 'DIRECT',
  );

  static bool isPrivateAddress(InternetAddress addr) =>
      isPrivateAddressBytes(addr.rawAddress);

  static void checkPublicUri(Uri uri) => checkPublicHttpsUri(uri);

  static Future<ConnectionTask<Socket>> _connectWeb(
    Uri uri,
    String? proxyHost,
    int? proxyPort,
  ) async {
    checkPublicUri(uri);
    final literal = InternetAddress.tryParse(uri.host);
    final addresses = literal == null
        ? await InternetAddress.lookup(
            uri.host,
          ).timeout(const Duration(seconds: 10))
        : [literal];
    if (addresses.isEmpty || addresses.any(isPrivateAddress)) {
      throw IdentityException('Disallowed public address for "${uri.host}"');
    }
    ConnectionTask<SecureSocket>? pending;
    var cancelled = false;

    Future<Socket> connect() async {
      SocketException? lastError;
      for (final address in addresses) {
        if (cancelled) break;
        try {
          // The address carries the DNS hostname for TLS and pins the dial
          // to the validated numeric address.
          final task = pending = await SecureSocket.startConnect(
            address,
            uri.hasPort ? uri.port : 443,
          );
          if (cancelled) task.cancel();
          final socket = await task.socket;
          if (!cancelled) return socket;
          socket.destroy();
        } on SocketException catch (error) {
          lastError = error;
        }
      }
      throw lastError ?? const SocketException('TLS connection cancelled');
    }

    return ConnectionTask.fromSocket(connect(), () {
      cancelled = true;
      pending?.cancel();
    });
  }

  static Duration _remaining(Stopwatch watch, Duration total) {
    final left = total - watch.elapsed;
    if (left <= Duration.zero) {
      throw TimeoutException('Outbound HTTP request exceeded overall deadline');
    }
    return left;
  }

  static void _abortStream(Stream<List<int>> stream) {
    unawaited(
      stream.listen((_) {}, onError: (Object _) {}).cancel().catchError((_) {}),
    );
  }

  Future<http.Response> get(Uri uri) async {
    final watch = Stopwatch()..start();
    for (var redirects = 0; redirects <= 5; redirects++) {
      checkPublicUri(uri);
      final request = http.Request('GET', uri)..followRedirects = false;
      final response = await _client
          .send(request)
          .timeout(_remaining(watch, timeout));
      final location = response.headers['location'];
      if (location == null ||
          !const {301, 302, 303, 307, 308}.contains(response.statusCode)) {
        final bytes = await readBoundedStream(
          response.stream,
          maxBytes: maxResponseBytes,
          timeout: _remaining(watch, timeout),
        );
        return http.Response.bytes(
          bytes,
          response.statusCode,
          request: response.request,
          headers: response.headers,
          isRedirect: response.isRedirect,
          persistentConnection: response.persistentConnection,
          reasonPhrase: response.reasonPhrase,
        );
      }
      _abortStream(response.stream);
      uri = uri.resolve(location);
    }
    throw IdentityException('Too many redirects resolving did:web');
  }

  void close() => _client.close();
}

/// SSRF-hardened [http.BaseClient] for untrusted ATProto/OAuth discovery and
/// token requests in production (`allowPrivateNetwork == false`).
///
/// Enforces HTTPS on port 443, DNS-pinned TLS via [DidWebClient], manual
/// redirect validation (GET/HEAD only, max 5 hops), and bounded response reads.
final class SafeHttpClient extends http.BaseClient {
  SafeHttpClient({
    this.maxResponseBytes = 256 * 1024,
    this.timeout = const Duration(seconds: 15),
    this.allowRedirects = true,
  }) : _inner = DidWebClient._newPinnedClient();

  final http.Client _inner;
  final bool allowRedirects;
  final int maxResponseBytes;
  final Duration timeout;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final watch = Stopwatch()..start();
    final follow = allowRedirects && request.followRedirects;
    var current = request;
    for (var redirects = 0; redirects <= 5; redirects++) {
      DidWebClient.checkPublicUri(current.url);
      current.followRedirects = false;
      final response = await _inner
          .send(current)
          .timeout(DidWebClient._remaining(watch, timeout));
      final location = response.headers['location'];
      final isRedirect =
          location != null &&
          const {301, 302, 303, 307, 308}.contains(response.statusCode);
      if (!follow ||
          !isRedirect ||
          (current.method != 'GET' && current.method != 'HEAD')) {
        final bytes = await readBoundedStream(
          response.stream,
          maxBytes: maxResponseBytes,
          timeout: DidWebClient._remaining(watch, timeout),
        );
        return http.StreamedResponse(
          Stream<List<int>>.value(bytes),
          response.statusCode,
          contentLength: bytes.length,
          request: response.request,
          headers: response.headers,
          isRedirect: response.isRedirect,
          persistentConnection: response.persistentConnection,
          reasonPhrase: response.reasonPhrase,
        );
      }
      DidWebClient._abortStream(response.stream);
      final nextUri = current.url.resolve(location);
      final sameOrigin =
          nextUri.scheme == current.url.scheme &&
          nextUri.host.toLowerCase() == current.url.host.toLowerCase() &&
          nextUri.port == current.url.port;
      final nextHeaders = <String, String>{};
      for (final entry in current.headers.entries) {
        final lower = entry.key.toLowerCase();
        if (!sameOrigin && (lower == 'authorization' || lower == 'cookie')) {
          continue;
        }
        nextHeaders[entry.key] = entry.value;
      }
      final next = http.Request(current.method, nextUri)
        ..headers.addAll(nextHeaders)
        ..followRedirects = false;
      current = next;
    }
    throw IdentityException('Too many redirects on outbound HTTPS request');
  }

  @override
  void close() => _inner.close();
}
