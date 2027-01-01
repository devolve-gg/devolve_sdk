// AGPL-3.0-only with the client SDK additional permission in the repository LICENSE.

part of 'public_records.dart';

/// Anonymous access to one AT Protocol repository. The PDS is resolved on
/// first read. Supply only a credential-free [client] when overriding HTTP.
final class PublicRepository {
  PublicRepository(this.did, {Uri? plcDirectory, this._client})
    : _document = publicDidDocumentUri(did, plcDirectory: plcDirectory);

  final String did;
  final Uri _document;
  final http.Client? _client;
  Uri? _pds;
  DateTime? _expires;

  PublicRecordReader collection(String nsid) =>
      PublicRecordReader._(did, nsid, _endpoint, _client, null);

  /// Fetches verified bytes from the owner's PDS. See [BlobException].
  Future<Uint8List> readBlob(
    Blob blob, {
    required int maxBytes,
    Future<void>? abort,
  }) => _readBlob(this, blob, maxBytes, abort);

  Future<Uri> _endpoint(Future<void>? abort) async {
    if (_pds != null && DateTime.now().isBefore(_expires!)) return _pds!;
    final client = _client ?? publicReadClient();
    try {
      final request = http.AbortableRequest(
        'GET',
        _document,
        abortTrigger: abort,
      )..followRedirects = false;
      final response = await client.send(request);
      if (response.statusCode != 200) {
        await response.stream.listen(null).cancel();
        throw PlayerRecordException(response.statusCode, 'DidResolutionFailed');
      }
      final bytes = await _responseBytes(response, 65536);
      final document = jsonDecode(utf8.decode(bytes));
      final endpoint = publicPdsFromDocument(did, document);
      _pds = endpoint;
      _expires = DateTime.now().add(const Duration(minutes: 1));
      return endpoint;
    } finally {
      if (_client == null) client.close();
    }
  }
}
