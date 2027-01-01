import 'dart:io';

import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:http/http.dart' as http;
import 'package:devolve_publishing/devolve_publishing.dart' as net;

/// The CLI's only credentialed client. Authorization follows the verified PDS
/// in the OAuth session. The provider enforces the scopes for each command.
class PublisherTransport extends http.BaseClient {
  PublisherTransport(
    this.transport,
    this.session,
    this.did, {
    this.authorizeReads = false,
    this.requiredScopes = const [],
  });
  final http.Client transport;
  final OAuthSessionManager session;
  final String did;
  final bool authorizeReads;
  final List<String> requiredScopes;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest original) async {
    if (original is! http.Request)
      throw StateError('Unsupported repository request.');
    final authorized = authorizeReads || original.method != 'GET';
    for (var attempt = 0; attempt < 3; attempt++) {
      final active = await session.getSession();
      if (active.sub != did ||
          Uri.parse(active.pds).origin != original.url.origin) {
        throw StateError('The authorized repository changed. Sign in again.');
      }
      if (active.tokenType.toLowerCase() != 'dpop' ||
          !requiredScopes.every(active.scope.split(RegExp(r'\s+')).contains)) {
        throw const net.PublishingException(
          'The repository grant no longer has the required permissions.',
        );
      }
      final req = net.request(
        original.method,
        original.url,
        headers: original.headers,
        body: original.bodyBytes,
      );
      if (authorized) {
        req.headers.addAll(await session.buildAuthHeaders(req.url, req.method));
      }
      final isUpload = req.url.path.endsWith('/com.atproto.repo.uploadBlob');
      final http.Response reply;
      try {
        reply = await net.response(
          transport,
          req,
          max: 128 * 1024,
          timeout: isUpload
              ? const Duration(minutes: 5)
              : const Duration(seconds: 60),
        );
      } on Object catch (error) {
        final transient =
            isUpload && (error is SocketException || error is http.ClientException);
        if (!transient || attempt >= 2) rethrow;
        // Large uploadBlob bodies can hit an early 401 / use_dpop_nonce
        // Connection: close before the client finishes writing. Prime the
        // DPoP nonce with a 0-byte authenticated POST to the same endpoint.
        try {
          final probeReq = net.request(
            'POST',
            req.url,
            headers: const {'Content-Type': 'application/octet-stream'},
            body: const [],
          );
          probeReq.headers.addAll(
            await session.buildAuthHeaders(probeReq.url, probeReq.method),
          );
          final probe = await net.response(
            transport,
            probeReq,
            max: 128 * 1024,
            timeout: const Duration(seconds: 15),
          );
          final probeNonce = probe.headers['dpop-nonce'];
          if (probeNonce != null) {
            await session.reportDpopNonce(req.url, probeNonce);
          }
          if (probe.statusCode == 401 &&
              probeNonce == null &&
              net.decode(probe)?['error'] != 'use_dpop_nonce') {
            await session.refreshOnUnauthorized(
              usedAccessToken: active.accessToken,
            );
          }
        } catch (_) {
          await session.refreshOnUnauthorized(
            usedAccessToken: active.accessToken,
          );
        }
        continue;
      }
      final nonce = reply.headers['dpop-nonce'];
      if (nonce != null) await session.reportDpopNonce(req.url, nonce);
      if (authorized && (reply.statusCode == 400 || reply.statusCode == 401)) {
        if (nonce != null && net.decode(reply)?['error'] == 'use_dpop_nonce')
          continue;
        if (reply.statusCode == 401 &&
            await session.refreshOnUnauthorized(
              usedAccessToken: active.accessToken,
            ))
          continue;
      }
      return http.StreamedResponse(
        Stream.value(reply.bodyBytes),
        reply.statusCode,
        headers: reply.headers,
      );
    }
    throw const net.PublishingException(
      'Repository authorization expired. Run devolve login.',
    );
  }
}
