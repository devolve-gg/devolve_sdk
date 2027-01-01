import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'hub_publisher.dart';
import 'release_http.dart' as net;
import 'release_manifest.dart';

bool _localHttp(Uri uri) =>
    uri.isScheme('http') &&
    const {'localhost', '127.0.0.1', '::1'}.contains(uri.host);

class ReleaseRepository {
  ReleaseRepository(this.credentials, this.publicClient, this.authorized)
    : hub = HubPublisher(client: authorized);
  final HubCredentials credentials;
  String get did => credentials.did;
  Uri get pds => credentials.pdsUrl;
  final http.Client publicClient, authorized;
  final HubPublisher hub;
  String uri(String collection, String key) => 'at://$did/$collection/$key';

  Future<Json?> read(String collection, String key) async {
    final endpoint = pds
        .resolve('/xrpc/com.atproto.repo.getRecord')
        .replace(
          queryParameters: {'repo': did, 'collection': collection, 'rkey': key},
        );
    final row = await net.readJson(authorized, endpoint, missing: true);
    if (row != null &&
        (row['uri'] != uri(collection, key) ||
            !validRecordCid(row['cid']) ||
            object(row['value'])[r'$type'] != collection)) {
      throw const net.PublishingException('Unexpected repository record.');
    }
    return row;
  }

  Future<Json> listings({String? cursor}) async {
    final endpoint = pds
        .resolve('/xrpc/com.atproto.repo.listRecords')
        .replace(
          queryParameters: {
            'repo': did,
            'collection': catalogCollection,
            'limit': '50',
            'cursor': ?cursor,
          },
        );
    final page = (await net.readJson(publicClient, endpoint))!;
    final rows = page['records'];
    final next = page['cursor'];
    if (rows is! List ||
        rows.length > 50 ||
        (next != null &&
            (next is! String ||
                next.length > 2048 ||
                next == cursor ||
                RegExp(r'[\x00-\x1f\x7f]').hasMatch(next)))) {
      throw const net.PublishingException('Invalid list of published games.');
    }
    final prefix = 'at://$did/$catalogCollection/';
    final listings = <Json>[];
    for (final row in rows.whereType<Json>()) {
      final address = row['uri'], value = row['value'];
      if (address is! String ||
          !address.startsWith(prefix) ||
          !validRecordCid(row['cid']) ||
          value is! Json ||
          value[r'$type'] != catalogCollection) {
        continue;
      }
      final key = address.substring(prefix.length);
      final url = value['playUrl'];
      final playable = url is String ? Uri.tryParse(url) : null;
      if (!isGameKey(key) ||
          playable == null ||
          !(playable.isScheme('https') ||
              (_localHttp(pds) && _localHttp(playable))) ||
          !playable.hasAuthority ||
          playable.host.isEmpty ||
          playable.userInfo.isNotEmpty) {
        continue;
      }
      listings.add({...row, 'key': key, 'url': playable.toString()});
    }
    return {'records': listings, 'cursor': next == '' ? null : next};
  }

  Future<Json> upload(Uint8List bytes, {String? expectedCid}) =>
      hub.uploadBuildFile(credentials, bytes, expectedCid: expectedCid);

  Future<Json> saveBuild(String key, Json manifest) =>
      hub.saveBuild(credentials, key, manifest);

  Future<Json> listRecords(
    String collection, {
    String? cursor,
    int limit = 50,
  }) async {
    final endpoint = pds
        .resolve('/xrpc/com.atproto.repo.listRecords')
        .replace(
          queryParameters: {
            'repo': did,
            'collection': collection,
            'limit': '$limit',
            'cursor': ?cursor,
          },
        );
    final page = (await net.readJson(publicClient, endpoint))!;
    final rows = page['records'];
    final next = page['cursor'];
    if (rows is! List ||
        rows.length > limit ||
        (next != null &&
            (next is! String ||
                next.length > 2048 ||
                next == cursor ||
                RegExp(r'[\x00-\x1f\x7f]').hasMatch(next)))) {
      throw const net.PublishingException('Invalid list of repository records.');
    }
    return {
      'records': rows.whereType<Json>().toList(),
      'cursor': next == '' ? null : next,
    };
  }

  Future<Json> putRecord(
    String collection,
    String key,
    Json record, {
    String? swapRecord,
    bool createOnly = false,
  }) async {
    if (createOnly && swapRecord != null) {
      throw ArgumentError('Choose createOnly or swapRecord.');
    }
    final endpoint = pds.resolve('/xrpc/com.atproto.repo.putRecord');
    final body = <String, dynamic>{
      'repo': did,
      'collection': collection,
      'rkey': key,
      'record': {...record, r'$type': collection},
      if (createOnly || swapRecord != null) 'swapRecord': swapRecord,
    };
    final result = (await net.readJson(
      authorized,
      endpoint,
      method: 'POST',
      body: body,
    ))!;
    if (result['uri'] != uri(collection, key) ||
        !validRecordCid(result['cid'])) {
      throw const net.PublishingException('Unexpected repository write result.');
    }
    return result;
  }

  Future<void> deleteRecord(
    String collection,
    String key, {
    String? swapRecord,
  }) async {
    final endpoint = pds.resolve('/xrpc/com.atproto.repo.deleteRecord');
    final body = <String, dynamic>{
      'repo': did,
      'collection': collection,
      'rkey': key,
      'swapRecord': ?swapRecord,
    };
    await net.readJson(
      authorized,
      endpoint,
      method: 'POST',
      body: body,
      allowEmpty: true,
    );
  }
}

/// Exchanges an AppView OAuth session for the linked build repository.
/// Keep this short-lived PDS credential out of logs and client URLs.
Future<ReleaseRepository> hostedBuildRepository(
  http.Client client,
  Uri appview,
  String session,
) async {
  final row = (await net.readJson(
    client,
    appview.resolve('/ident/hosted-publisher'),
    method: 'POST',
    headers: {'authorization': 'Bearer $session'},
    timeout: const Duration(seconds: 60),
  ))!;
  final did = row['did'], access = row['accessJwt'], url = row['pdsUrl'];
  final pds = url is String ? Uri.tryParse(url) : null;
  final loopback = pds != null && _localHttp(pds) && _localHttp(appview);
  if (did is! String ||
      !did.startsWith('did:plc:') ||
      !validDid(did) ||
      access is! String ||
      access.isEmpty ||
      pds == null ||
      pds.host.isEmpty ||
      pds.userInfo.isNotEmpty ||
      pds.hasQuery ||
      pds.hasFragment ||
      (pds.path.isNotEmpty && pds.path != '/') ||
      (!pds.isScheme('https') && !loopback)) {
    throw const net.PublishingException('Invalid hosted repository session.');
  }
  return ReleaseRepository(
    HubCredentials(did: did, pdsUrl: pds, accessToken: access),
    client,
    client,
  );
}
