import 'dart:convert';
import 'dart:typed_data';

import 'package:devolve_atproto/devolve_atproto.dart' as at;
import 'package:http/http.dart' as http;

/// Default portable AT Protocol collections copied when upgrading a guest DID
/// to a permanent Bluesky / AT Protocol account. Ephemeral records such as
/// `gg.devolve.world` are intentionally excluded.
const defaultPortableCollections = <String>[
  'gg.devolve.game.assetSet',
  'gg.devolve.game.activity',
];

/// Credentials and endpoint for one PDS repository (either the guest's
/// `pds.devolve.gg` repo or the destination Bluesky / ATProto PDS).
class PdsEndpoint {
  PdsEndpoint({
    required this.pdsUrl,
    required this.did,
    this.accessToken,
    this.authHeaders,
    this.client,
  }) {
    if (accessToken == null && authHeaders == null && client == null) {
      throw ArgumentError('Provide accessToken, authHeaders, or client.');
    }
  }

  final Uri pdsUrl;
  final String did;

  /// Bearer JWT (e.g. guest PDS access JWT). Used when [authHeaders] is null.
  final String? accessToken;

  /// Optional per-request auth header builder (e.g. for Bluesky OAuth DPoP
  /// proofs bound to the HTTP method and URL).
  final Future<Map<String, String>> Function(String method, Uri url)?
  authHeaders;

  /// Optional pre-authorized HTTP client (e.g. an OAuth client that signs
  /// requests directly). When supplied, [migrateGuestRecords] uses this client
  /// for requests to this endpoint without closing it.
  final http.Client? client;

  Future<Map<String, String>> headersFor(String method, Uri url) async {
    if (authHeaders != null) return authHeaders!(method, url);
    if (accessToken != null) return {'Authorization': 'Bearer $accessToken'};
    return const {};
  }
}

/// Summary returned by [migrateGuestRecords].
class GuestMigrationResult {
  const GuestMigrationResult({
    required this.migratedRecords,
    required this.migratedBlobs,
    required this.deletedSourceRecords,
  });

  final int migratedRecords;
  final int migratedBlobs;
  final int deletedSourceRecords;
}

class GuestMigrationException implements Exception {
  const GuestMigrationException(this.message, {this.statusCode});
  final String message;
  final int? statusCode;

  @override
  String toString() => statusCode == null
      ? 'GuestMigrationException: $message'
      : 'GuestMigrationException($statusCode): $message';
}

/// Copies portable records and their referenced blobs from a guest PDS
/// ([source]) into a permanent AT Protocol PDS ([target]).
///
/// Safety guarantees:
/// - Preserves the original `rkey` via `com.atproto.repo.putRecord`, so
///   retrying after a network drop is 100% idempotent.
/// - Deduplicates blob uploads by CID across all records.
/// - Only deletes source records (when [deleteSource] is `true`) **after**
///   every blob upload and `putRecord` succeeds — a mid-flight failure never
///   causes data loss on the guest repo.
/// - Runs [beforeSourceCleanup] after copying, before any source deletion.
Future<GuestMigrationResult> migrateGuestRecords({
  required PdsEndpoint source,
  required PdsEndpoint target,
  List<String> collections = defaultPortableCollections,
  bool deleteSource = true,
  http.Client? httpClient,
  Future<void> Function()? beforeSourceCleanup,
}) async {
  final sharedClient =
      httpClient ??
      (source.client != null && target.client != null ? null : http.Client());
  final ownsSharedClient = httpClient == null && sharedClient != null;
  final sourceClient = source.client ?? sharedClient!;
  final targetClient = target.client ?? sharedClient!;
  try {
    final copied = <({String collection, String rkey, String? cid})>[];
    final uploadedBlobs = <String>{};

    for (final collection in collections.toSet()) {
      String? cursor;
      do {
        final listUrl = source.pdsUrl.replace(
          path: '/xrpc/com.atproto.repo.listRecords',
          queryParameters: {
            'repo': source.did,
            'collection': collection,
            'limit': '100',
            'cursor': ?cursor,
          },
        );
        final listRes = await sourceClient.get(
          listUrl,
          headers: await source.headersFor('GET', listUrl),
        );
        if (listRes.statusCode != 200) {
          throw GuestMigrationException(
            'listRecords failed for $collection',
            statusCode: listRes.statusCode,
          );
        }
        final body = jsonDecode(listRes.body) as Map<String, dynamic>;
        final records = (body['records'] as List? ?? const [])
            .cast<Map<String, dynamic>>();

        for (final entry in records) {
          final uri = entry['uri'] as String? ?? '';
          final value = entry['value'];
          if (value is! Map<String, dynamic>) continue;
          final rkey = _rkeyFromUri(uri);
          if (rkey == null) continue;

          // 1. Copy any referenced blobs (deduplicated by CID).
          final blobs = <_BlobRef>[];
          _collectBlobs(value, blobs);
          for (final blob in blobs) {
            if (!uploadedBlobs.add(blob.cid)) continue;
            final bytes = await _fetchBlob(sourceClient, source, blob.cid);
            final cid = at.fileCid(bytes);
            if (cid != blob.cid) {
              throw const GuestMigrationException(
                'The source blob does not match its CID.',
              );
            }
            await _uploadBlob(targetClient, target, bytes, blob.mimeType, cid);
          }

          // 2. Write the record to target preserving its rkey (idempotent).
          await _putRecord(targetClient, target, collection, rkey, value);
          copied.add((
            collection: collection,
            rkey: rkey,
            cid: entry['cid'] as String?,
          ));
        }

        final next = body['cursor'];
        cursor = next is String && next.isNotEmpty ? next : null;
      } while (cursor != null);
    }

    // 3. Commit the account link before removing any source copies.
    if (beforeSourceCleanup != null) await beforeSourceCleanup();
    var deleted = 0;
    if (deleteSource) {
      for (final item in copied) {
        await _deleteRecord(
          sourceClient,
          source,
          item.collection,
          item.rkey,
          item.cid,
        );
        deleted++;
      }
    }

    return GuestMigrationResult(
      migratedRecords: copied.length,
      migratedBlobs: uploadedBlobs.length,
      deletedSourceRecords: deleted,
    );
  } finally {
    if (ownsSharedClient) sharedClient.close();
  }
}

Future<Uint8List> _fetchBlob(
  http.Client client,
  PdsEndpoint source,
  String cid,
) async {
  final url = source.pdsUrl.replace(
    path: '/xrpc/com.atproto.sync.getBlob',
    queryParameters: {'did': source.did, 'cid': cid},
  );
  final res = await client.get(
    url,
    headers: await source.headersFor('GET', url),
  );
  if (res.statusCode != 200) {
    throw GuestMigrationException(
      'getBlob failed for $cid',
      statusCode: res.statusCode,
    );
  }
  return res.bodyBytes;
}

Future<void> _uploadBlob(
  http.Client client,
  PdsEndpoint target,
  Uint8List bytes,
  String mimeType,
  String cid,
) async {
  final url = target.pdsUrl.resolve('/xrpc/com.atproto.repo.uploadBlob');
  try {
    await at.uploadBlob(
      client,
      target.pdsUrl,
      bytes,
      mimeType: mimeType,
      expectedCid: cid,
      headers: await target.headersFor('POST', url),
    );
  } on at.BlobUploadException catch (error) {
    throw GuestMigrationException(error.toString(), statusCode: error.status);
  }
}

Future<void> _putRecord(
  http.Client client,
  PdsEndpoint target,
  String collection,
  String rkey,
  Map<String, dynamic> record,
) async {
  final url = target.pdsUrl.replace(path: '/xrpc/com.atproto.repo.putRecord');
  final headers = {
    ...await target.headersFor('POST', url),
    'Content-Type': 'application/json',
  };
  final res = await client.post(
    url,
    headers: headers,
    body: jsonEncode({
      'repo': target.did,
      'collection': collection,
      'rkey': rkey,
      'record': record,
    }),
  );
  if (res.statusCode != 200 && res.statusCode != 201) {
    throw GuestMigrationException(
      'putRecord failed for $collection/$rkey',
      statusCode: res.statusCode,
    );
  }
}

Future<void> _deleteRecord(
  http.Client client,
  PdsEndpoint source,
  String collection,
  String rkey,
  String? cid,
) async {
  final url = source.pdsUrl.replace(
    path: '/xrpc/com.atproto.repo.deleteRecord',
  );
  final headers = {
    ...await source.headersFor('POST', url),
    'Content-Type': 'application/json',
  };
  final res = await client.post(
    url,
    headers: headers,
    body: jsonEncode({
      'repo': source.did,
      'collection': collection,
      'rkey': rkey,
      'swapRecord': ?cid,
    }),
  );
  if (res.statusCode != 200 && res.statusCode != 204) {
    throw GuestMigrationException(
      'deleteRecord failed for $collection/$rkey',
      statusCode: res.statusCode,
    );
  }
}

String? _rkeyFromUri(String uri) {
  if (!uri.startsWith('at://')) return null;
  final parts = uri.substring(5).split('/');
  if (parts.length != 3 || parts[2].isEmpty) return null;
  return parts[2];
}

void _collectBlobs(Object? node, List<_BlobRef> out) {
  if (node is Map) {
    if (node[r'$type'] == 'blob') {
      final ref = node['ref'];
      final cid = ref is Map ? ref[r'$link'] : null;
      final mime = node['mimeType'];
      if (cid is String && cid.isNotEmpty) {
        out.add(
          _BlobRef(
            cid: cid,
            mimeType: mime is String && mime.isNotEmpty
                ? mime
                : 'application/octet-stream',
          ),
        );
      }
      return;
    }
    for (final value in node.values) {
      _collectBlobs(value, out);
    }
  } else if (node is List) {
    for (final item in node) {
      _collectBlobs(item, out);
    }
  }
}

class _BlobRef {
  const _BlobRef({required this.cid, required this.mimeType});
  final String cid;
  final String mimeType;
}
