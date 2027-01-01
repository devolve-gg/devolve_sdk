import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_worlds/pds.dart';

/// Hardened SSRF-safe outbound HTTP utilities and ATProto DID→PDS resolution.
///
/// When `allowPrivateNetwork` is false (production default):
/// - Only `https://` on port 443 is permitted.
/// - DNS resolution rejects any host with a private, loopback, link-local,
///   multicast, ULA, CGNAT, NAT64, 6to4, Teredo, or non-global-unicast IP.
/// - `https://` connections use [SecureSocket.startConnect] with the resolved
///   [InternetAddress] (preserving the DNS hostname for TLS SNI/SAN checks
///   while pinning the validated IP).

final RegExp _webHostPattern = RegExp(
  r'^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?'
  r'(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$',
);

final RegExp _plcDidPattern = RegExp(r'^did:plc:[a-z2-7]+$');

/// Returns true when [addr] is non-public (loopback, private, link-local,
/// multicast, CGNAT, cloud metadata, unspecified `::`, ULA, NAT64, 6to4,
/// Teredo, or any non-global-unicast IPv6 address).
bool isPrivateIpAddress(InternetAddress addr) {
  if (addr.isLoopback || addr.isLinkLocal || addr.isMulticast) return true;
  final raw = addr.rawAddress;
  if (addr.type == InternetAddressType.IPv4 && raw.length == 4) {
    final a = raw[0], b = raw[1];
    if (a == 0 || a == 10 || a == 127 || a >= 224) return true;
    if (a == 100 && b >= 64 && b <= 127) return true; // CGNAT 100.64.0.0/10
    if (a == 169 && b == 254) return true; // link-local / cloud metadata
    if (a == 172 && b >= 16 && b <= 31) return true;
    if (a == 192 && b == 168) return true;
    return false;
  }
  if (addr.type == InternetAddressType.IPv6 && raw.length == 16) {
    final isV4Mapped =
        raw.sublist(0, 10).every((b) => b == 0) &&
        raw[10] == 0xff &&
        raw[11] == 0xff;
    if (isV4Mapped) {
      return isPrivateIpAddress(
        InternetAddress.fromRawAddress(
          raw.sublist(12),
          type: InternetAddressType.IPv4,
        ),
      );
    }
    // Require IPv6 global unicast (2000::/3) — this automatically rejects
    // unspecified (::), loopback (::1), ULA (fc00::/7), link-local (fe80::/10),
    // multicast (ff00::/8), and NAT64 (64:ff9b::/96). Also exclude 6to4
    // (2002::/16) and Teredo (2001:0000::/32).
    if ((raw[0] & 0xe0) != 0x20) return true;
    if (raw[0] == 0x20 && raw[1] == 0x02) return true;
    if (raw[0] == 0x20 && raw[1] == 0x01 && raw[2] == 0 && raw[3] == 0) {
      return true;
    }
    return false;
  }
  return true;
}

/// Validates [uri] for outbound requests. Throws [SocketException] if blocked.
void validateOutboundUri(Uri uri, {required bool allowPrivateNetwork}) {
  final scheme = uri.scheme.toLowerCase();
  if (uri.host.isEmpty || uri.userInfo.isNotEmpty) {
    throw SocketException('Invalid outbound URI: ${uri.host}');
  }
  if (allowPrivateNetwork) {
    if (scheme != 'http' && scheme != 'https') {
      throw SocketException('Unsupported URI scheme: $scheme');
    }
    return;
  }
  final host = uri.host.toLowerCase();
  final literal = InternetAddress.tryParse(host);
  if (scheme != 'https' ||
      (uri.hasPort && uri.port != 443) ||
      host == 'localhost' ||
      host.endsWith('.localhost') ||
      (literal == null
          ? !_webHostPattern.hasMatch(host)
          : isPrivateIpAddress(literal))) {
    throw SocketException('Blocked outbound URI destination: $host');
  }
}

/// Builds an [HttpClient] that pins DNS and enforces TLS when
/// [allowPrivateNetwork] is false.
HttpClient buildSafeHttpClient({
  required bool allowPrivateNetwork,
  Duration connectionTimeout = const Duration(seconds: 5),
}) {
  final client = HttpClient()
    ..connectionTimeout = connectionTimeout
    ..findProxy = (_) => 'DIRECT';
  if (!allowPrivateNetwork) {
    client.connectionFactory =
        (Uri uri, String? proxyHost, int? proxyPort) async {
          validateOutboundUri(uri, allowPrivateNetwork: false);
          final literal = InternetAddress.tryParse(uri.host);
          final addresses = literal == null
              ? await InternetAddress.lookup(
                  uri.host,
                ).timeout(connectionTimeout)
              : [literal];
          if (addresses.isEmpty || addresses.any(isPrivateIpAddress)) {
            throw SocketException(
              'Blocked private/non-public address for ${uri.host}',
            );
          }
          final port = uri.hasPort ? uri.port : 443;
          ConnectionTask<SecureSocket>? pending;
          var cancelled = false;

          Future<Socket> connect() async {
            SocketException? lastError;
            for (final address in addresses) {
              if (cancelled) break;
              try {
                // `address` retains the DNS hostname for TLS SNI/SAN checks
                // while pinning the TCP dial to the validated IP.
                final task = pending = await SecureSocket.startConnect(
                  address,
                  port,
                );
                if (cancelled) task.cancel();
                final socket = await task.socket;
                if (!cancelled) return socket;
                socket.destroy();
              } on SocketException catch (error) {
                lastError = error;
              }
            }
            throw lastError ??
                SocketException('TLS connection failed for ${uri.host}');
          }

          return ConnectionTask.fromSocket(connect(), () {
            cancelled = true;
            pending?.cancel();
          });
        };
  }
  return client;
}

/// Fetch one public resource without redirects. The deadline covers connection,
/// headers and the whole body. Cancel rejected bodies instead of draining them.
/// A null body indicates an unsuccessful response or a size limit violation.
Future<({int status, Uint8List? bytes})> boundedPublicGet(
  HttpClient http,
  Uri uri, {
  required bool allowPrivateNetwork,
  required int maxBytes,
  Duration timeout = const Duration(seconds: 5),
}) async {
  validateOutboundUri(uri, allowPrivateNetwork: allowPrivateNetwork);
  final watch = Stopwatch()..start();
  Duration remaining() {
    final left = timeout - watch.elapsed;
    if (left <= Duration.zero) throw TimeoutException('Public GET timed out');
    return left;
  }

  final opening = http.getUrl(uri);
  final request = await opening.timeout(
    timeout,
    onTimeout: () {
      unawaited(
        opening.then<void>((req) => req.abort(), onError: (Object _) {}),
      );
      throw TimeoutException('Public GET connection timed out');
    },
  );
  request.followRedirects = false;
  final HttpClientResponse response;
  try {
    final wait = remaining();
    response = await request.close().timeout(wait);
  } catch (_) {
    request.abort();
    rethrow;
  }
  final status = response.statusCode;
  if (status != HttpStatus.ok || response.contentLength > maxBytes) {
    await response.listen(null).cancel();
    return (status: status, bytes: null);
  }
  final body = BytesBuilder(copy: false);
  final chunks = StreamIterator(response);
  try {
    while (true) {
      final wait = remaining();
      if (!await chunks.moveNext().timeout(wait)) break;
      final chunk = chunks.current;
      if (body.length + chunk.length > maxBytes) {
        return (status: status, bytes: null);
      }
      body.add(chunk);
    }
    return (status: status, bytes: body.takeBytes());
  } finally {
    await chunks.cancel();
  }
}

/// Resolves [did] (`did:plc:` or `did:web:`) to its validated ATProto PDS
/// origin, or null if resolution fails or violates SSRF rules.
Future<String?> resolvePdsOrigin(
  HttpClient http,
  String did, {
  required String plcDirectoryUrl,
  required bool allowPrivateNetwork,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final Uri docUri;
  if (did.startsWith('did:plc:')) {
    if (!_plcDidPattern.hasMatch(did)) return null;
    docUri = Uri.parse('$plcDirectoryUrl/$did');
  } else {
    final web = webDidDocumentUri(
      did,
      allowPrivateNetwork: allowPrivateNetwork,
    );
    if (web == null) return null;
    docUri = web;
  }
  try {
    final response = await boundedPublicGet(
      http,
      docUri,
      allowPrivateNetwork: allowPrivateNetwork,
      maxBytes: 64 * 1024,
      timeout: timeout,
    );
    final bytes = response.bytes;
    if (bytes == null) return null;
    final origin = pdsOriginFromDocument(
      did,
      jsonDecode(utf8.decode(bytes)),
      allowPrivateNetwork: allowPrivateNetwork,
    );
    if (origin == null) return null;
    validateOutboundUri(origin, allowPrivateNetwork: allowPrivateNetwork);
    return origin.origin;
  } catch (_) {
    return null;
  }
}
