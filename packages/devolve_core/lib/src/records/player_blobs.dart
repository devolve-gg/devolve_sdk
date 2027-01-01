// AGPL-3.0-only with the client SDK additional permission in the repository LICENSE.

part of 'public_records.dart';

enum BlobFailure { missing, invalid, unavailable, cancelled }

final class BlobException implements Exception {
  const BlobException(this.reason, this.message, {this.statusCode});
  final BlobFailure reason;
  final String message;
  final int? statusCode;

  @override
  String toString() => 'Blob ${reason.name}: $message';
}

/// Parses the modern AT Protocol wire shape before any numeric coercion.
Blob parseBlob(Object? value) {
  if (value case {
    r'$type': 'blob',
    'ref': {r'$link': String cid},
    'size': int size,
    'mimeType': String mime,
  }) {
    final blob = Blob(
      ref: BlobRef(link: cid),
      mimeType: mime,
      size: size,
    );
    _validateBlob(blob);
    return blob;
  }
  throw const BlobException(
    BlobFailure.invalid,
    'Invalid AT Protocol blob reference.',
  );
}

void _validateBlob(Blob blob) {
  final link = blob.ref.link;
  if (blob.$type == 'blob' &&
      blob.size >= 0 &&
      at.validMimeType(blob.mimeType) &&
      link.length == 59) {
    try {
      final cid = CID.parse(link);
      if (cid.codec == Multicodec.raw && cid.toString() == link) return;
    } on InvalidCidError {
      // Report malformed CIDs through the same error contract as other metadata.
    }
  }
  throw const BlobException(
    BlobFailure.invalid,
    'Invalid AT Protocol blob reference.',
  );
}

Future<Blob> _uploadBlob(
  Uri pds,
  http.Client? supplied,
  String? token,
  Uint8List bytes,
  String mimeType,
) async {
  final client = supplied ?? http.Client();
  try {
    return parseBlob(
      await at.uploadBlob(
        client,
        pds,
        bytes,
        mimeType: mimeType,
        headers: {if (token != null) 'authorization': 'Bearer $token'},
      ),
    );
  } on at.BlobUploadException catch (error) {
    throw BlobException(
      error.status == null ? BlobFailure.invalid : BlobFailure.unavailable,
      error.toString(),
      statusCode: error.status,
    );
  } finally {
    if (supplied == null) client.close();
  }
}

Future<Uint8List> _readBlob(
  PublicRepository repo,
  Blob blob,
  int maxBytes,
  Future<void>? abort,
) async {
  if (maxBytes < 0) throw ArgumentError.value(maxBytes, 'maxBytes');
  _validateBlob(blob);
  if (blob.size > maxBytes) {
    throw const BlobException(
      BlobFailure.invalid,
      'Declared size exceeds the byte limit.',
    );
  }
  final client = repo._client ?? publicReadClient();
  try {
    final pds = await repo._endpoint(abort);
    final url = pds
        .resolve('/xrpc/com.atproto.sync.getBlob')
        .replace(queryParameters: {'did': repo.did, 'cid': blob.ref.link});
    final response = await client.send(
      http.AbortableRequest('GET', url, abortTrigger: abort)
        ..followRedirects = false,
    );
    if (response.statusCode != 200) {
      throw await _blobReadError(response);
    }
    try {
      final bytes = await _responseBytes(response, blob.size);
      if (bytes.length != blob.size || at.fileCid(bytes) != blob.ref.link) {
        throw const BlobException(
          BlobFailure.invalid,
          'Downloaded bytes differ from the blob reference.',
        );
      }
      return bytes;
    } on FormatException {
      throw const BlobException(
        BlobFailure.invalid,
        'Downloaded bytes exceed the declared size.',
      );
    }
  } on BlobException {
    rethrow;
  } on http.RequestAbortedException {
    throw const BlobException(BlobFailure.cancelled, 'Read cancelled.');
  } on Exception catch (e) {
    throw BlobException(
      BlobFailure.unavailable,
      e.toString(),
      statusCode: e is PlayerRecordException ? e.statusCode : null,
    );
  } finally {
    if (repo._client == null) client.close();
  }
}

Future<BlobException> _blobReadError(http.StreamedResponse response) async {
  final status = response.statusCode;
  var missing = status == 404 || status == 410;
  if (status == 400) {
    try {
      final body = jsonDecode(
        utf8.decode(await _responseBytes(response, 4096)),
      );
      missing =
          body is Map &&
          (body['error'] == 'BlobNotFound' ||
              (body['error'] == 'InvalidRequest' &&
                  body['message'] == 'Blob not found'));
    } on FormatException {
      // An unrecognized PDS error is not evidence of absence.
    }
  } else {
    await response.stream.listen(null).cancel();
  }
  return BlobException(
    missing ? BlobFailure.missing : BlobFailure.unavailable,
    'PDS returned HTTP $status.',
    statusCode: status,
  );
}
