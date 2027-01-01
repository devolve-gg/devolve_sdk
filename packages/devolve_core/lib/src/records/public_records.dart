// AGPL-3.0-only with the client SDK additional permission in the repository LICENSE.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:atproto_core/atproto_core.dart'
    show Blob, BlobRef, CID, InvalidCidError, Multicodec;
import 'package:http/http.dart' as http;
import 'package:devolve_atproto/devolve_atproto.dart' as at;

import 'public_did.dart';
import 'public_get.dart' if (dart.library.js_interop) 'public_get_web.dart';

export 'package:atproto_core/atproto_core.dart' show Blob, BlobRef;

part 'public_repository.dart';
part 'player_blobs.dart';
part 'record_watch.dart';

/// The public record and version returned by its PDS.
typedef PlayerRecord = ({String cid, Map<String, dynamic> value});

/// A PDS error. An InvalidSwap indicates a conditional save lost a race.
final class PlayerRecordException implements Exception {
  const PlayerRecordException(this.statusCode, this.code);
  final int statusCode;
  final String? code;
  @override
  String toString() =>
      'Player record request failed (HTTP $statusCode, ${code ?? 'unknown error'})';
}

/// A player whose public records can be accessed through their PDS session.
abstract interface class PlayerSession {
  /// Adapts an existing OAuth session. The caller owns and refreshes [client].
  /// Supply [appViewSession] from the game's AppView to link a guest or mint
  /// multiplayer tickets for this DID.
  factory PlayerSession.authorized({
    required String did,
    required Uri pdsUrl,
    required http.Client client,
    String? handle,
    String? appViewSession,
  }) = _AuthorizedPlayerSession;

  factory PlayerSession.withAccessToken({
    required String did,
    required Uri pdsUrl,
    required String accessToken,
    http.Client? client,
    String? handle,
    String? appViewSession,
  }) = _AuthorizedPlayerSession.withAccessToken;

  /// Uploads binary data and verifies the CID, size and MIME type returned by the PDS.
  Future<Blob> uploadBlob(Uint8List bytes, {required String mimeType});
  String get did;
  PublicPlayerRecords publicRecords(String collection);
}

final class _AuthorizedPlayerSession implements PlayerSession {
  _AuthorizedPlayerSession({
    required this.did,
    required this.pdsUrl,
    required http.Client this.client,
    this.handle,
    this.appViewSession,
  }) : accessToken = null;

  _AuthorizedPlayerSession.withAccessToken({
    required this.did,
    required this.pdsUrl,
    required String this.accessToken,
    this.client,
    this.handle,
    this.appViewSession,
  });

  @override
  final String did;
  final String? handle;
  final Uri pdsUrl;
  final http.Client? client;
  final String? accessToken;
  final String? appViewSession;

  @override
  Future<Blob> uploadBlob(Uint8List bytes, {required String mimeType}) =>
      _uploadBlob(pdsUrl, client, accessToken, bytes, mimeType);

  @override
  PublicPlayerRecords publicRecords(String collection) =>
      PublicPlayerRecords._(did, pdsUrl, collection, client, accessToken);
}

/// Reads and watches public records in a single collection.
base class PublicRecordReader {
  PublicRecordReader._(
    this.did,
    this.collection,
    this._endpoint,
    this._client,
    this._token,
  ) {
    if (!_nsid.hasMatch(collection) || collection.length > 317) {
      throw ArgumentError.value(
        collection,
        'collection',
        'Invalid collection NSID',
      );
    }
  }

  static final _nsid = RegExp(
    r'^[A-Za-z](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z][A-Za-z0-9]{0,62}$',
  );
  static final _key = RegExp(r'^[A-Za-z0-9._:~-]{1,512}$');

  final String did, collection;
  final FutureOr<Uri> Function(Future<void>? abort) _endpoint;
  final http.Client? _client;
  final String? _token;

  Map<String, String> _address(String key) {
    if (!_key.hasMatch(key) || key == '.' || key == '..') {
      throw ArgumentError.value(key, 'key', 'Invalid AT Protocol record key');
    }
    return {'repo': did, 'collection': collection, 'rkey': key};
  }

  /// Returns null when the PDS reports a missing record.
  Future<PlayerRecord?> load(String key) => _load(key, null);

  /// Immediately emits the current record (or null), then observed changes by CID.
  /// Read errors are stream errors; listening subscriptions retry with backoff.
  Stream<PlayerRecord?> watch(
    String key, {
    Duration interval = const Duration(seconds: 2),
  }) {
    _address(key);
    return _watchRecord((abort) => _load(key, abort), interval);
  }

  Future<PlayerRecord?> _load(String key, Future<void>? abort) async {
    final address = _address(key);
    final pds = await _endpoint(abort);
    final uri = pds
        .resolve('/xrpc/com.atproto.repo.getRecord')
        .replace(queryParameters: address);
    final row = await _request(
      http.AbortableRequest('GET', uri, abortTrigger: abort),
      allowMissing: true,
    );
    if (row == null) return null;
    final cid = _recordCid(row, key);
    final value = row['value'];
    if (value is! Map<String, dynamic> || value[r'$type'] != collection) {
      throw const FormatException('Unexpected public record type.');
    }
    return (cid: cid, value: value);
  }

  String _recordCid(Map<String, dynamic> row, String key) {
    final cid = row['cid'];
    if (row['uri'] != 'at://$did/$collection/$key' ||
        cid is! String ||
        cid.isEmpty) {
      throw const FormatException('Unexpected public record reference.');
    }
    return cid;
  }

  Future<Map<String, dynamic>?> _request(
    http.Request request, {
    bool allowMissing = false,
    bool allowEmpty = false,
  }) async {
    request.followRedirects = false;
    if (_token != null) request.headers['authorization'] = 'Bearer $_token';
    // Anonymous repository reads must omit cookies even on a same-origin PDS.
    final client =
        _client ?? (_token == null ? publicReadClient() : http.Client());
    try {
      final response = await client.send(request);
      final bytes = await _responseBytes(response, 2 * 1024 * 1024);
      final ok = response.statusCode >= 200 && response.statusCode < 300;
      if (ok && allowEmpty && bytes.isEmpty) {
        return const <String, dynamic>{};
      }
      Object? body;
      try {
        body = jsonDecode(utf8.decode(bytes));
      } on FormatException {
        if (ok) rethrow;
      }
      if (!ok) {
        final code = body is Map ? body['error'] : null;
        if (allowMissing &&
            (response.statusCode == 400 || response.statusCode == 404) &&
            code == 'RecordNotFound') {
          return null;
        }
        throw PlayerRecordException(
          response.statusCode,
          code is String ? code : null,
        );
      }
      if (body is! Map<String, dynamic>) {
        throw const FormatException('Invalid PDS response.');
      }
      return body;
    } finally {
      if (_client == null) client.close();
    }
  }
}

/// Named slots in one public AT Protocol collection in the player's repo.
final class PublicPlayerRecords extends PublicRecordReader {
  final Uri _pds;

  PublicPlayerRecords.withAccessToken({
    required String did,
    required Uri pdsUrl,
    required String collection,
    required String accessToken,
    http.Client? client,
  }) : this._(did, pdsUrl, collection, client, accessToken);

  PublicPlayerRecords._(
    String did,
    Uri pds,
    String collection,
    http.Client? client,
    String? token,
  ) : _pds = pds,
      super._(did, collection, (_) => pds, client, token) {
    at.checkPdsOrigin(_pds);
  }

  /// Creates or replaces a public record. Supply [expectedCid] to update only
  /// the version you read, or [createOnly] for the first save to an empty slot.
  Future<String> save(
    String key,
    Map<String, dynamic> value, {
    String? expectedCid,
    bool createOnly = false,
  }) async {
    if (createOnly && expectedCid != null) {
      throw ArgumentError('Choose createOnly or expectedCid.');
    }
    if (value.containsKey(r'$type') && value[r'$type'] != collection) {
      throw ArgumentError('The record type must match its collection.');
    }
    final request =
        http.Request('POST', _pds.resolve('/xrpc/com.atproto.repo.putRecord'))
          ..headers['content-type'] = 'application/json'
          ..bodyBytes = utf8.encode(
            jsonEncode({
              ..._address(key),
              'record': {...value, r'$type': collection},
              if (createOnly || expectedCid != null) 'swapRecord': expectedCid,
            }),
          );
    return _recordCid((await _request(request))!, key);
  }

  /// Atomic read-modify-write backed by AT Protocol CID compare-and-swap.
  /// Retries up to [maxRetries] times if another tab or device wins a write race.
  Future<PlayerRecord> update(
    String key,
    FutureOr<Map<String, dynamic>> Function(Map<String, dynamic>? current)
    updater, {
    int maxRetries = 5,
  }) async {
    if (maxRetries < 0) {
      throw ArgumentError.value(maxRetries, 'maxRetries', 'Must be >= 0');
    }
    for (var attempt = 0; ; attempt++) {
      final existing = await load(key);
      final next = await updater(existing?.value);
      try {
        final cid = await save(
          key,
          next,
          expectedCid: existing?.cid,
          createOnly: existing == null,
        );
        return (
          cid: cid,
          value: <String, dynamic>{...next, r'$type': collection},
        );
      } on PlayerRecordException catch (error) {
        final conflict = error.code == 'InvalidSwap' || error.statusCode == 409;
        if (!conflict || attempt >= maxRetries) rethrow;
      }
    }
  }

  /// Deletes a public record from this collection. Supply [expectedCid] to
  /// delete only if the record has not changed since it was read.
  Future<void> delete(String key, {String? expectedCid}) async {
    final request =
        http.Request(
            'POST',
            _pds.resolve('/xrpc/com.atproto.repo.deleteRecord'),
          )
          ..headers['content-type'] = 'application/json'
          ..bodyBytes = utf8.encode(
            jsonEncode({..._address(key), 'swapRecord': ?expectedCid}),
          );
    await _request(request, allowEmpty: true);
  }
}

/// Internal accessor for SDK account migration and handle resolution.
({
  Uri pdsUrl,
  String? accessToken,
  http.Client? client,
  String? handle,
  String? appViewSession,
})?
authorizedSessionDetails(PlayerSession session) {
  if (session is _AuthorizedPlayerSession) {
    return (
      pdsUrl: session.pdsUrl,
      accessToken: session.accessToken,
      client: session.client,
      handle: session.handle,
      appViewSession: session.appViewSession,
    );
  }
  return null;
}

Future<Uint8List> _responseBytes(
  http.StreamedResponse response,
  int limit,
) async {
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in response.stream) {
    if (bytes.length + chunk.length > limit) {
      throw const FormatException(
        'Public repository response exceeds the size limit.',
      );
    }
    bytes.add(chunk);
  }
  return bytes.takeBytes();
}
