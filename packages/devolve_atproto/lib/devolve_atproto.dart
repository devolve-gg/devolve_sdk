// AGPL-3.0-only with the client SDK additional permission in the repository LICENSE.

/// Portable AT Protocol raw blob identifiers and verified uploads.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';
import 'package:multiformats/multiformats.dart';

String fileCid(List<int> bytes) =>
    fileCidFromDigest(sha256.convert(bytes).bytes);

/// Encodes a SHA-256 digest as a CIDv1 for raw blob bytes.
String fileCidFromDigest(List<int> digest) {
  if (digest.length != 32) {
    throw const FormatException('Invalid SHA-256 digest.');
  }
  return CID.fromList([1, 0x55, 0x12, 0x20, ...digest]).toString();
}

bool validMimeType(String value) {
  if (value.contains(RegExp(r'[\x00-\x1f\x7f]'))) return false;
  try {
    return !MediaType.parse(value).mimeType.contains('*');
  } on FormatException {
    return false;
  }
}

void checkPdsOrigin(Uri pds) {
  final loopback = const {'localhost', '127.0.0.1', '::1'}.contains(pds.host);
  if (!(pds.isScheme('https') || pds.isScheme('http') && loopback) ||
      pds.host.isEmpty ||
      pds.userInfo.isNotEmpty ||
      pds.hasQuery ||
      pds.hasFragment ||
      !{'', '/'}.contains(pds.path)) {
    throw ArgumentError('Expected a secure PDS origin.');
  }
}

/// HTTP status is absent for an invalid success response. Never expose PDS
/// response bodies or credentials in a diagnostic.
final class BlobUploadException implements Exception {
  const BlobUploadException({this.status, this.code});
  final int? status;
  final String? code;

  @override
  String toString() => status == null
      ? 'The PDS returned an unexpected blob descriptor.'
      : 'Blob upload failed (HTTP $status).';
}

/// The caller owns [client] and supplies OAuth via the client or bearer headers.
/// Omit [mimeType] only for generic files whose type the PDS may detect.
/// [expectedCid] can reuse the hash computed when preparing a release.
Future<Map<String, dynamic>> uploadBlob(
  http.Client client,
  Uri pds,
  List<int> bytes, {
  String? mimeType,
  String? expectedCid,
  Map<String, String> headers = const {},
  Duration timeout = const Duration(seconds: 60),
}) async {
  checkPdsOrigin(pds);
  if (mimeType != null && !validMimeType(mimeType)) {
    throw ArgumentError.value(mimeType, 'mimeType');
  }
  final cid = expectedCid ?? fileCid(bytes);
  final request =
      http.Request('POST', pds.resolve('/xrpc/com.atproto.repo.uploadBlob'))
        ..followRedirects = false
        ..headers.addAll(headers)
        ..headers['content-type'] = mimeType ?? 'application/octet-stream'
        ..bodyBytes = bytes;
  final response = await client.send(request).timeout(timeout);
  final status = response.statusCode >= 200 && response.statusCode < 300
      ? null
      : response.statusCode;
  final body = BytesBuilder(copy: false);
  await for (final chunk in response.stream.timeout(timeout)) {
    if (body.length + chunk.length > 65536) {
      throw BlobUploadException(status: status);
    }
    body.add(chunk);
  }
  final Object? reply;
  try {
    reply = jsonDecode(utf8.decode(body.takeBytes()));
  } on FormatException {
    throw BlobUploadException(status: status);
  }
  if (status != null) {
    final code = reply is Map ? reply['error'] : null;
    throw BlobUploadException(
      status: status,
      code: code is String ? code : null,
    );
  }
  final blob = reply is Map ? reply['blob'] : null;
  if (blob case {
    r'$type': 'blob',
    'ref': {r'$link': String link},
    'size': int size,
    'mimeType': String type,
  }) {
    if (link == cid &&
        size == bytes.length &&
        (mimeType == null ? validMimeType(type) : type == mimeType)) {
      return {
        r'$type': 'blob',
        'ref': {r'$link': link},
        'size': size,
        'mimeType': type,
      };
    }
  }
  throw const BlobUploadException();
}
