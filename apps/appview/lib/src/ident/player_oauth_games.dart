import 'dart:convert';

import 'package:atproto_identity/atproto_identity.dart';
import 'package:atproto_oauth_client/http_utils.dart' show readBoundedStream;
import 'package:devolve_oauth/devolve_oauth.dart' show PlayerOAuthClient;
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:http/http.dart' as http;

import '../appview_store.dart';

/// Resolves the published grants for the game and keeps each issued client
/// metadata document stable for authorization and later token refreshes.
final class PlayerOAuthGames {
  PlayerOAuthGames(this.store, this.read);

  factory PlayerOAuthGames.fromNetwork(
    AppViewStore store,
    IdentityResolver resolver,
    http.Client client,
  ) => PlayerOAuthGames(store, (did, collection, key) async {
    const timeout = Duration(seconds: 10);
    final identity = await resolver.resolve(did).timeout(timeout);
    final url = Uri.parse(identity.pds)
        .resolve('/xrpc/com.atproto.repo.getRecord')
        .replace(
          queryParameters: {'repo': did, 'collection': collection, 'rkey': key},
        );
    final response = await client
        .send(http.Request('GET', url)..followRedirects = false)
        .timeout(timeout);
    final bytes = await readBoundedStream(
      response.stream,
      maxBytes: maxManifest + 8192,
      timeout: timeout,
    );
    if (response.statusCode == 400 || response.statusCode == 404) return null;
    if (response.statusCode != 200)
      throw StateError('The game repository is unavailable.');
    return object(jsonDecode(utf8.decode(bytes)));
  });

  final AppViewStore store;
  final Future<Json?> Function(String did, String collection, String key) read;

  Future<PlayerOAuthClient> resolve(String game) async {
    final parts = game.startsWith('at://')
        ? game.substring(5).split('/')
        : const <String>[];
    if (parts.length != 3 ||
        !validDid(parts.first) ||
        parts[1] != catalogCollection ||
        !isGameKey(parts.last) ||
        store.isGameBlocked(game)) {
      throw const FormatException('Expected a published game catalog URI.');
    }
    final build = await publishedGameBuild(parts.first, parts.last, (
      did,
      collection,
      key,
    ) {
      if (store.isDidBlocked(did)) {
        throw const FormatException('The game repository is unavailable.');
      }
      return read(did, collection, key);
    });
    final rawName = build.manifest['name'] ?? build.listing['name'];
    final name =
        rawName is String &&
            rawName.trim().isNotEmpty &&
            utf8.encode(rawName).length <= 64
        ? rawName
        : 'Devolve game';
    final collections = playerRecordCollections(build.manifest);
    final id = hashJson([game, name, collections]);
    store.savePlayerOAuthClient(id, name, collections);
    return (id: id, name: name, collections: collections);
  }

  PlayerOAuthClient? lookup(String id) {
    final saved = store.playerOAuthClient(id);
    return saved == null
        ? null
        : (id: id, name: saved.name, collections: saved.collections);
  }
}
