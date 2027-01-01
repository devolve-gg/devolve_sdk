/// The hub's HTTP surface: the public directory API (`/v1/games`,
/// `/v1/games/{did}/{rkey}`, `/v1/activity`) and the hub page (`/hub/`),
/// all served by the node. Reads only — publishing is a write to the
/// developer's own repository (the SDK's `HubPublisher`), which the node
/// sees on the firehose.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:devolve_publishing/devolve_publishing.dart' show validDid;
import 'package:devolve_worlds/devolve_worlds.dart' show WorldStatus;

import '../appview_store.dart';
import '../listener_gates.dart' show OriginGate, applyCorsHeaders;
import 'analytics/analytics.dart';
import 'announcer.dart';
import 'directory.dart';
import 'firehose.dart';
import 'hub_assets.dart';
import 'jetstream.dart';
import 'play_cache.dart';

export 'announcer.dart'
    show CatalogAnnouncer, buildAnnouncementPost, slugifyGameName;
export 'analytics/analytics.dart';
export 'directory.dart';
export 'jetstream.dart'
    show DidIdentityResolver, JetstreamConsumer, jetstreamEndpoint;

/// The games hub, wired: the directory (its tables in the node's store), the
/// firehose consumer filling it, and the HTTP surface. [source] is the PDS
/// origin the records are seen on — where their blobs are fetched from.
final class GamesHub {
  GamesHub._(
    this.directory,
    this.firehose,
    this.api, {
    this.jetstream,
    this.announcer,
    this.resolver,
    this.playCache,
    this.rollup,
    this.analytics,
  });

  final GameDirectory directory;
  final FirehoseConsumer firehose;
  final JetstreamConsumer? jetstream;
  final CatalogAnnouncer? announcer;
  final DidIdentityResolver? resolver;
  final HubApi api;
  final PlayCacheInvalidator? playCache;

  /// Catalog analytics, when an [AnalyticsStore] path was given.
  final CatalogRollup? rollup;
  final AnalyticsStore? analytics;

  /// [firehoseUrl] is the WebSocket XRPC endpoint to consume
  /// (`wss://host/xrpc/com.atproto.sync.subscribeRepos`); [source] the PDS
  /// origin those records live on.
  factory GamesHub.open({
    required AppViewStore store,
    required Uri firehoseUrl,
    required Uri source,
    Uri? jetstreamUrl,
    Uri? entryway,
    PurgeTags? purgeTags,
    Duration jetstreamInitialRewind = const Duration(hours: 24),
    String plcDirectoryUrl = 'https://plc.directory',
    ({
      Uri pdsUrl,
      String identifier,
      String appPassword,
      Uri siteUrl,
      Duration graceWindow,
    })?
    announcerConfig,
    String? docsUrl,
    Uri? siteUrl,
    Set<String> blockedDids = const {},
    Set<String> blockedGames = const {},
    bool allowPrivateNetwork = false,
    List<String> allowedOrigins = const [],
    Map<String, int> Function()? playingNowByGame,
    Future<String?> Function(DirectoryGame game)? authorityDid,
    String? analyticsPath,
    Set<String>? runtimeNodes,
    DateTime Function()? now,
    void Function(String message)? log,
  }) {
    final resolver = DidIdentityResolver(
      plcDirectoryUrl: plcDirectoryUrl,
      entryway: entryway ?? source,
      allowPrivateNetwork: allowPrivateNetwork,
    );
    final directory = GameDirectory(
      store.directoryDb,
      source: source.toString(),
      blockedDids: blockedDids,
      authorityDid: authorityDid,
      blockedGames: blockedGames,
      isDidBlocked: store.isDidBlocked,
      isGameBlocked: store.isGameBlocked,
      verifiedHandle: (did) async {
        final handle = await resolver.canonicalHandle(did);
        return handle == '' ? null : handle;
      },
      allowPrivateNetwork: allowPrivateNetwork,
      now: now,
    );

    final playCache = purgeTags == null
        ? null
        : (PlayCacheInvalidator(
            store.directoryDb,
            store.policyDb,
            purgeTags,
            log: log,
          )..start());
    void identityChanged(String did, String? handle) {
      resolver.invalidate(did, handle);
      playCache?.identityChanged(did, handle);
    }

    final firehose = FirehoseConsumer(
      endpoint: firehoseUrl,
      sink: directory,
      onIdentity: identityChanged,
      log: log,
    )..start();

    CatalogAnnouncer? announcer;
    if (announcerConfig != null) {
      announcer = CatalogAnnouncer(
        directory: directory,
        resolver: resolver,
        pdsUrl: announcerConfig.pdsUrl,
        identifier: announcerConfig.identifier,
        appPassword: announcerConfig.appPassword,
        siteUrl: announcerConfig.siteUrl,
        graceWindow: announcerConfig.graceWindow,
        allowPrivateNetwork: allowPrivateNetwork,
        log: log,
      )..start(skipPreexisting: true);
    }

    JetstreamConsumer? jetstream;
    if (jetstreamUrl != null) {
      final normalizedJs = jetstreamEndpoint(jetstreamUrl);
      final cursorKey = 'jetstream:${normalizedJs.host}${normalizedJs.path}';
      jetstream = JetstreamConsumer(
        endpoint: normalizedJs,
        sink: directory,
        readCursor: () => directory.cursorFor(cursorKey),
        writeCursor: (timeUs) => directory.saveCursorFor(cursorKey, timeUs),
        resolver: resolver,
        onIdentity: identityChanged,
        fallbackSourceOrigin: source.toString(),
        initialRewind: jetstreamInitialRewind,
        log: log,
      )..start();
    }

    final analytics = analyticsPath == null
        ? null
        : AnalyticsStore.open(analyticsPath, now: now);
    final rollup = analytics == null
        ? null
        : (CatalogRollup(
            directory: directory,
            store: analytics,
            now: now,
            log: log,
            runtimeNodes: runtimeNodes,
          )..start());

    return GamesHub._(
      directory,
      firehose,
      HubApi(
        directory: directory,
        resolveHandle: resolver.resolveHandle,
        canonicalHandle: resolver.canonicalHandle,
        playCache: playCache,
        docsUrl: docsUrl,
        siteUrl: siteUrl ?? announcerConfig?.siteUrl,
        allowedOrigins: allowedOrigins,
        playingNowByGame:
            playingNowByGame ??
            (analytics == null
                ? null
                : () => analytics.runtimePlayingNowByGame(
                    (now ?? DateTime.now)(),
                  )),
        authorityDid: authorityDid,
        log: log,
      ),
      jetstream: jetstream,
      playCache: playCache,
      announcer: announcer,
      resolver: resolver,
      rollup: rollup,
      analytics: analytics,
    );
  }

  /// The HTTP routes; false for paths that are not the hub's.
  Future<bool> handle(HttpRequest request) => api.handle(request);

  Future<void> close() async {
    await rollup?.stop();
    await firehose.stop();
    await jetstream?.stop();
    await announcer?.stop();
    await playCache?.close();
    resolver?.close();
    analytics?.close();
  }
}

class HubApi {
  HubApi({
    required this.directory,
    this.resolveHandle,
    this.canonicalHandle,
    this.playCache,
    this.docsUrl,
    this.siteUrl,
    List<String> allowedOrigins = const [],
    this.playingNowByGame,
    this.authorityDid,
    this.log,
  }) : originGate = OriginGate(allowedOrigins);

  final GameDirectory directory;
  final OriginGate originGate;
  final PlayCacheInvalidator? playCache;
  final Future<String?> Function(String)? resolveHandle;
  final Future<String?> Function(String)? canonicalHandle;
  final Map<String, int> Function()? playingNowByGame;
  final Future<String?> Function(DirectoryGame game)? authorityDid;

  /// Where the "publish your game" instructions live (the docs site); the
  /// hub page links there when set.
  final String? docsUrl;

  /// Public hub site origin used to build canonical `/play/...` URLs in
  /// `/sitemap-games.xml`.
  final Uri? siteUrl;
  final void Function(String message)? log;

  /// Handles `/v1/games*`, `/v1/activity`, `/sitemap-games.xml`, and `/hub*`;
  /// false for the rest.
  Future<bool> handle(HttpRequest request) async {
    final path = request.uri.path;
    final segments = request.uri.pathSegments;
    if (path == '/sitemap-games.xml') {
      if (request.method != 'GET' && request.method != 'HEAD') {
        await _error(request, 405, 'method_not_allowed', 'Use GET.');
        return true;
      }
      await _sitemapGames(request);
      return true;
    }
    if (path == '/v1/games' ||
        path == '/v1/activity' ||
        path == '/v1/worlds' ||
        path == '/v1/sessions' ||
        (segments.length >= 2 &&
            segments[0] == 'v1' &&
            segments[1] == 'games')) {
      if (request.method == 'OPTIONS') {
        request.response.statusCode = 204;
        _applyCors(request);
        request.response.headers.set('Access-Control-Allow-Methods', 'GET');
        await request.response.close();
        return true;
      }
      try {
        await _api(request, segments);
      } catch (error) {
        log?.call('request failed: $error');
        try {
          await _error(request, 500, 'internal', 'internal error');
        } on StateError {
          /* already answered */
        }
      }
      return true;
    }
    if (path == '/hub' || path == '/hub/') {
      if (request.method != 'GET') return false;
      await _html(request, hubPageHtml(docsUrl), 'text/html; charset=utf-8');
      return true;
    }
    if (path == '/hub/app.js' && request.method == 'GET') {
      await _html(request, hubAppJs, 'text/javascript; charset=utf-8');
      return true;
    }
    if (path == '/hub/hub.css' && request.method == 'GET') {
      await _html(request, hubCss, 'text/css; charset=utf-8');
      return true;
    }
    return false;
  }

  Future<void> _api(HttpRequest request, List<String> segments) async {
    final q = request.uri.queryParameters;
    final path = request.uri.path;
    if (request.method != 'GET') {
      return _error(request, 405, 'method_not_allowed', 'Use GET.');
    }
    if (path == '/v1/games/resolve') {
      var handle = (q['handle'] ?? '').toLowerCase();
      final actorDid = q['did'];
      final slug = (q['slug'] ?? '').toLowerCase();
      if ((actorDid == null
              ? handle.isEmpty
              : !validDid(actorDid) || handle.isNotEmpty) ||
          handle.length > 253 ||
          !RegExp(r'^[a-z0-9-]{1,256}$').hasMatch(slug)) {
        return _error(
          request,
          400,
          'invalid_route',
          'Expected a handle or DID and a game slug.',
        );
      }
      final did = actorDid ?? await resolveHandle?.call(handle);
      if (actorDid != null && directory.resolveGame(actorDid, slug) != null) {
        final verified = await canonicalHandle?.call(actorDid);
        if (verified == null) {
          return _error(
            request,
            503,
            'identity_unavailable',
            'Publisher identity unavailable.',
          );
        }
        handle = verified;
      }
      final match = did == null ? null : directory.resolveGame(did, slug);
      if (match == null) {
        return _error(request, 404, 'not_found', 'Unknown game.');
      }
      return _json(request, 200, {
        'game': match.game.toJson(),
        'handle': handle,
        'slug': match.slug,
        'slugUnique': match.unique,
        'source': match.game.source,
        if (playCache != null)
          'cacheTags': playCache!.tagsFor(
            handle: handle,
            did: match.game.did,
            game: match.game.uri,
            slug: match.slug,
          ),
      });
    }
    if (path == '/v1/games/playing') {
      final uris = request.uri.queryParametersAll['game'] ?? const <String>[];
      if (uris.isEmpty || uris.length > GameDirectory.maxLimit) {
        return _error(
          request,
          400,
          'invalid_games',
          'Provide 1 to 50 game URIs.',
        );
      }
      final playing = playingNowByGame?.call() ?? const <String, int>{};
      return _json(request, 200, {
        'counts': {
          for (final uri in directory.listedUris(uris)) uri: playing[uri] ?? 0,
        },
      });
    }
    if (path == '/v1/games') {
      final limit = int.tryParse(q['limit'] ?? '') ?? 30;
      final tag = q['tag']?.trim();
      if (tag != null && tag.length > 24) {
        return _error(request, 400, 'invalid_tag', 'Unknown tag.');
      }
      final page = directory.games(
        tag: tag == null || tag.isEmpty ? null : tag,
        limit: limit,
        cursor: q['cursor'],
      );
      if (q['view'] == 'cards') {
        return _json(request, 200, {
          'items': [for (final game in page.games) game.card()],
          'cursor': ?page.cursor,
        }, revalidate: true);
      }
      final playing = playingNowByGame?.call() ?? const <String, int>{};
      return _json(request, 200, {
        'items': [
          for (final game in page.games)
            game.toJson(playingNow: playing[game.uri] ?? 0),
        ],
        'cursor': ?page.cursor,
      });
    }
    if (path == '/v1/activity') {
      final page = directory.activity(
        limit: int.tryParse(q['limit'] ?? '') ?? 30,
        cursor: q['cursor'],
      );
      return _json(request, 200, {'items': page.items, 'cursor': ?page.cursor});
    }
    if (path == '/v1/worlds' || path == '/v1/sessions') {
      final limit = (int.tryParse(q['limit'] ?? '') ?? 50).clamp(1, 100);
      final filter = q['status']?.trim() ?? WorldStatus.active.wireValue;
      final status = WorldStatus.tryParseStored(filter);
      if (status == null && filter.isNotEmpty && filter != 'all') {
        return _error(request, 400, 'invalid_status', 'Unknown world status.');
      }
      final ownerDid = (q['ownerDid'] ?? q['host'])?.trim();
      final items = directory.sessions(
        game: q['game']?.trim(),
        hostDid: ownerDid,
        status: status,
        limit: limit,
      );
      return _json(request, 200, {'items': items});
    }
    if (segments.length == 4) {
      final did = segments[2], rkey = segments[3];
      // A direct-PDS candidate can be new, stale, or blocked. Only the first
      // case authorizes a fallback. Keep the ordinary detail API unchanged.
      if (q.containsKey('launchSlug')) {
        if (directory.launchBlocked(did, rkey)) {
          return _error(request, 451, 'blocked', 'Game unavailable.');
        }
        if (directory.tombstoned(did, rkey)) {
          return _error(request, 410, 'unpublished', 'Game unpublished.');
        }
        final match = directory.resolveGame(
          did,
          q['launchSlug']!.toLowerCase(),
        );
        if (match != null) {
          return _json(request, 200, {
            'game': match.game.toJson(),
            'source': match.game.source,
            'slugUnique': match.unique,
            'slug': match.slug,
          });
        }
        if (directory.game(did, rkey) != null) {
          return _error(request, 410, 'stale_route', 'Game route has changed.');
        }
        return _error(request, 404, 'unindexed', 'Game is not indexed yet.');
      }
      final game = directory.game(did, rkey);
      if (game == null) {
        return _error(
          request,
          404,
          'not_found',
          directory.tombstoned(did, rkey)
              ? 'This game was unpublished.'
              : 'Unknown game.',
        );
      }
      final playing = playingNowByGame?.call() ?? const <String, int>{};
      String? gameAuthorityDid;
      try {
        gameAuthorityDid = await authorityDid?.call(game);
      } catch (_) {
        log?.call('Authority lookup unavailable for ${game.uri}');
      }
      return _json(request, 200, {
        'game': game.toJson(
          playingNow: playing[game.uri] ?? 0,
          authorityDid: gameAuthorityDid,
        ),
      }, revalidate: true);
    }
    return _error(request, 404, 'not_found', 'unknown route');
  }

  void _applyCors(HttpRequest request) {
    final segments = request.uri.pathSegments;
    // Public game details are read by SDKs on external and opaque game origins.
    if (segments.length == 4 &&
        segments[0] == 'v1' &&
        segments[1] == 'games' &&
        !request.uri.queryParameters.containsKey('launchSlug')) {
      request.response.headers.set(
        HttpHeaders.accessControlAllowOriginHeader,
        '*',
      );
    } else {
      applyCorsHeaders(request, originGate);
    }
  }

  Future<void> _json(
    HttpRequest request,
    int status,
    Map<String, dynamic> body, {
    bool revalidate = false,
  }) async {
    final response = request.response;
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.headers.set('Cache-Control', 'no-store');
    _applyCors(request);
    final bytes = utf8.encode(jsonEncode(body));
    if (revalidate) {
      final tag = 'W/"${sha256.convert(bytes)}"';
      response.headers.set('ETag', tag);
      response.headers.set('Cache-Control', 'public, no-cache');
      final validators = request.headers['if-none-match'] ?? const <String>[];
      if (validators.expand((line)=>line.split(',')).any((item) {
        final candidate = item.trim();
        return candidate == '*' || candidate == tag || candidate == tag.substring(2);
      })) {
        response.statusCode = HttpStatus.notModified;
        return response.close();
      }
    }
    response.add(bytes);
    await response.close();
  }

  Future<void> _error(
    HttpRequest request,
    int status,
    String code,
    String message,
  ) => _json(request, status, {
    'error': {'code': code, 'message': message},
  });

  Future<void> _sitemapGames(HttpRequest request) async {
    final configured =
        siteUrl ??
        (docsUrl == null
            ? null
            : Uri.tryParse(docsUrl!)?.replace(
                path: '',
                query: null,
                fragment: null,
              ));
    final fallback = Uri(
      scheme: request.requestedUri.scheme,
      host: request.requestedUri.host,
      port: request.requestedUri.hasPort ? request.requestedUri.port : null,
    );
    final origin = (configured != null && configured.host.isNotEmpty
            ? configured
            : fallback)
        .toString()
        .replaceFirst(RegExp(r'/+$'), '');

    final buf = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
      ..writeln(
        '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">',
      );
    for (final entry in directory.sitemapGames()) {
      final gameSegment = entry.slugUnique
          ? entry.slug
          : '${entry.slug}--${entry.rkey}';
      final loc =
          '$origin/play/${Uri.encodeComponent(entry.did)}/${Uri.encodeComponent(gameSegment)}';
      final utc = entry.updatedAt.toUtc();
      final lastmod =
          '${utc.year.toString().padLeft(4, '0')}-'
          '${utc.month.toString().padLeft(2, '0')}-'
          '${utc.day.toString().padLeft(2, '0')}';
      buf
        ..writeln('  <url>')
        ..writeln('    <loc>${_xmlEscape(loc)}</loc>')
        ..writeln('    <lastmod>$lastmod</lastmod>')
        ..writeln('  </url>');
    }
    buf.writeln('</urlset>');

    final response = request.response;
    response.statusCode = 200;
    response.headers.contentType = ContentType.parse(
      'application/xml; charset=utf-8',
    );
    response.headers.set('Cache-Control', 'public, max-age=300');
    response.headers.set('X-Content-Type-Options', 'nosniff');
    if (request.method != 'HEAD') {
      response.write(buf.toString());
    }
    await response.close();
  }

  static String _xmlEscape(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');

  Future<void> _html(
    HttpRequest request,
    String body,
    String contentType,
  ) async {
    final response = request.response;
    response.statusCode = 200;
    response.headers.contentType = ContentType.parse(contentType);
    response.headers.set('Cache-Control', 'no-store');
    // Like the panel: no inline script or style, everything from this
    // origin; cover art loads from the PDSes the catalog records live on.
    response.headers.set(
      'Content-Security-Policy',
      "default-src 'self'; script-src 'self'; style-src 'self'; "
          "connect-src 'self'; img-src 'self' data: https: http://localhost:* "
          "http://127.0.0.1:*; frame-ancestors 'none'",
    );
    response.headers.set('X-Content-Type-Options', 'nosniff');
    response.write(body);
    await response.close();
  }
}
