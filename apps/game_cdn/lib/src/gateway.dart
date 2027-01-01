import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:devolve_atproto/player_service_auth.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:devolve_publishing/release_content_type.dart';
import 'package:web/web.dart' as web;

import 'archive.dart';
import 'devolve_hosting.dart';
import 'game_shell.dart';
import 'delivery.dart';
import 'invoke.dart' as invoke;
import 'public_repository.dart';
import 'release_cache.dart';

extension type _Assets(JSObject _) implements JSObject {
  external JSPromise<web.Response> fetch(web.Request request);
}

const _noCache = {'Cache-Control': 'no-store'};
const _immutableCache = {
  'Cache-Control': 'public, max-age=31536000, immutable',
};
const _cors = {'Access-Control-Allow-Origin': '*', ..._noCache};
const _callbackPath = '/api/agent-auth/callback';
final _launch = RegExp(
  '^/([gb])/([a-z2-7]{24}|did:web:[a-z0-9.-]{1,253})/([0-9a-f]{32}|$gameKeyPatternSource)/(.*)\$',
);
final _preview = RegExp('^preview/($gameKeyPatternSource)/(.*)\$');
final _pinned = RegExp(r'^at/([0-9a-f]{32})/(.*)$');
final _hex64 = RegExp(r'^[0-9a-f]{64}$');
final _html = RegExp(r'\.html?$', caseSensitive: false);

web.Response _unavailable(int status) =>
    web.Response(null, responseOptions(status, _noCache));
web.Response _data(Object? value) => jsonResponse(value, 200, _cors);

Json? _object(Object? value) => value is Json ? value : null;
List<Json> _files(Object? value) => (value as List).cast<Json>();
Json? _file(List<Json> files, String path) =>
    files.where((file) => file['path'] == path).firstOrNull;
String _cid(Json file) => file['blob']['ref'][r'$link'] as String;
int _size(Json file) => file['blob']['size'] as int;
@JS('console.error')
external void _log(String label, String message);

class Gateway {
  Gateway(this.env, this.cache);
  final ReleaseCache cache;
  final HostEnv env;
  JSFunction? get _transport => env.binding<JSFunction>('PUBLIC_FETCH');
  late final Uri? _appview = httpsOrigin(env.text('APPVIEW_ORIGIN'));
  ReleaseArchiveStore? get _archive =>
      env.binding<ReleaseArchiveStore>('GAME_ARCHIVE');
  bool get _workers => invoke.workerEnabled(env);
  bool get _worldWorkers => invoke.worldWorkerEnabled(env);
  Uri get _realtimeOrigin =>
      httpsOrigin(
        env.text('WORKER_SESSION_URL') ?? env.text('WORKER_EXECUTOR_URL'),
      ) ??
      Uri.https('realtime.devolve.gg');

  /// What the moderation call returns: whether the game may be shown at all,
  /// and whether its shell may report play events.
  ({bool blocked, bool browserReporting, String? catalogCid}) _moderation(
    Map<String, dynamic> row,
  ) {
    if (row['blocked'] is! bool) {
      throw StateError('Invalid moderation response.');
    }
    // Absent means an AppView older than the setting, where reporting stays
    // on: the same default the config has.
    final reporting = row['browserReporting'];
    return (
      blocked: row['blocked'] as bool,
      catalogCid: validRecordCid(row['catalogCid'])
          ? row['catalogCid'] as String
          : null,
      browserReporting: reporting is bool ? reporting : true,
    );
  }

  Future<({bool blocked, bool browserReporting, String? catalogCid})>
  _isBlocked(Uri origin, String did, {String? game}) async {
    final url = origin
        .resolve('/v1/moderation')
        .replace(
          queryParameters: {
            'did': did,
            'game': ?game,
            if (game != null) 'catalog': '1',
          },
        );
    final response = await fetchWithoutRedirects(
      url,
      web.RequestInit(signal: web.AbortSignal.timeout(5000)),
      _transport,
    );
    if (!response.ok) throw StateError('Moderation service unavailable.');
    return _moderation(
      object(jsonDecode(utf8.decode(await _bytes(response, 1024)))),
    );
  }

  /// `POST /v1/play-events`: the game shell's report, same-origin so the
  /// shell's `connect-src 'self'` covers it. Forwards to AppView, which
  /// validates the content and stores it. This side bounds the body and
  /// nothing else: one validator, on the side that owns the data.
  ///
  /// Every POST gets a 204 whatever AppView answered, and AppView being
  /// down is not the player's problem. The body is never read into a log.
  /// Without an AppView origin there is nothing to forward to; still a
  /// 204, so a misconfigured gateway does not surface in the console of
  /// every player.
  Future<web.Response> _proxyPlayEvents(web.Request request) async {
    if (request.method == 'OPTIONS') {
      return web.Response(null, responseOptions(204, _playEventHeaders));
    }
    if (request.method != 'POST') return _unavailable(405);
    final appview = _appview;
    if (appview != null) {
      try {
        final body = (await request.arrayBuffer().toDart).toDart;
        // Oversize bodies are dropped here rather than forwarded: a
        // flooded gateway should not become a flooded AppView.
        if (body.lengthInBytes <= 8 * 1024) {
          final headers = <String, String>{
            'Content-Type': 'application/json',
          };
          final proxySecret = env.text('PLAY_EVENTS_PROXY_SECRET')?.trim();
          if (proxySecret != null && proxySecret.isNotEmpty) {
            headers['X-Devolve-Play-Proxy'] = proxySecret;
            final clientIp = _playEventClientIp(request);
            if (clientIp != null && clientIp.isNotEmpty) {
              final digest = Hmac(
                sha256,
                utf8.encode(proxySecret),
              ).convert(utf8.encode(clientIp)).toString();
              headers['X-Devolve-Client-Key'] = digest.substring(0, 32);
            }
          }
          await fetchUsing(
            appview.resolve('/v1/play-events'),
            web.RequestInit(
              method: 'POST',
              body: body.toJS,
              headers: headers.jsify() as web.HeadersInit,
              signal: web.AbortSignal.timeout(5000),
              // The gateway's own fetch, not PUBLIC_FETCH: this is an
              // internal hop, and must not be subject to the egress rules
              // that keep the gateway from fetching arbitrary URLs.
            ),
            null,
          );
        }
      } catch (_) {
        // Analytics never affects play.
      }
    }
    return web.Response(null, responseOptions(204, _playEventHeaders));
  }

  static String? _playEventClientIp(web.Request request) {
    final cf = request.headers.get('CF-Connecting-IP')?.trim();
    if (cf != null && cf.isNotEmpty) return cf;
    final xff = request.headers.get('X-Forwarded-For')?.trim();
    if (xff != null && xff.isNotEmpty) {
      final first = xff.split(',').first.trim();
      if (first.isNotEmpty) return first;
    }
    return null;
  }

  static const _playEventHeaders = {
    'Cache-Control': 'no-store',
    'Access-Control-Allow-Origin': '*',
    'Access-Control-Allow-Methods': 'POST',
    'Access-Control-Allow-Headers': 'content-type',
  };

  Future<web.Response> _rpc(
    String pds,
    String method,
    Map<String, String> parameters, {
    int timeoutMs = 12000,
  }) => fetchUsing(
    Uri.parse(
      pds,
    ).resolve('/xrpc/$method').replace(queryParameters: parameters),
    web.RequestInit(
      redirect: 'manual',
      signal: web.AbortSignal.timeout(timeoutMs),
    ),
    _transport,
  );

  Future<Uint8List> _bytes(web.Response response, int limit) =>
      publicBytes(response.body, response.headers, limit);

  Future<Json?> _record(
    String pds,
    String did,
    String collection,
    String key,
  ) async {
    final response = await _rpc(pds, 'com.atproto.repo.getRecord', {
      'repo': did,
      'collection': collection,
      'rkey': key,
    });
    if (response.status == 404) return null;
    if (response.status == 400 &&
        object(
              jsonDecode(utf8.decode(await _bytes(response, 8192))),
            )['error'] ==
            'RecordNotFound') {
      return null;
    }
    if (!response.ok) throw StateError('PDS returned ${response.status}');
    final row = object(
      jsonDecode(utf8.decode(await _bytes(response, maxManifest + 16384))),
    );
    if (row['uri'] != 'at://$did/$collection/$key' ||
        !validRecordCid(row['cid']) ||
        _object(row['value'])?[r'$type'] != collection) {
      throw StateError('Unexpected record.');
    }
    return row;
  }

  Future<Json?> _release(
    Uri url,
    String did,
    String key,
    Object? expected,
    String? pds,
  ) async {
    final cacheKey = '${url.origin}/.devolve-cache/v2/build/$did/$key';
    final cached = await cache.get(cacheKey);
    if (cached != null) {
      final row = object(jsonDecode((await cached.text().toDart).toDart));
      if (expected == null || row['cid'] == expected) return row;
    }
    final row = await _record(
      pds ?? await publisherPds(did, _transport),
      did,
      buildCollection,
      key,
    );
    if (row == null ||
        (expected != null && row['cid'] != expected) ||
        manifestKey(object(row['value'])) != key)
      return null;
    await cache.put(
      cacheKey,
      utf8.encode(jsonEncode(row)),
      const Duration(minutes: 5),
    );
    return row;
  }

  Future<web.Response> fetch(web.Request request) async {
    final url = Uri.parse(request.url);
    if (request.headers.has('Service-Worker')) return _unavailable(405);
    if (url.path == '/v1/play-events') return _proxyPlayEvents(request);
    if (!['GET', 'HEAD'].contains(request.method)) {
      return _unavailable(405);
    }
    final route = url.path;
    final publisher = httpsOrigin(env.text('PUBLISHER_ORIGIN'));
    final hasPublisher =
        publisher != null &&
        publisher.origin != url.origin &&
        publisher.origin != httpsOrigin(env.text('GAME_ORIGIN'))?.origin;
    if (route == '/robots.txt') {
      const robots = 'User-agent: *\nDisallow: /\n';
      return web.Response(
        request.method == 'HEAD' ? null : robots.toJS,
        responseOptions(200, {
          'Content-Type': 'text/plain; charset=utf-8',
          'Cache-Control': 'public, max-age=86400',
          'X-Content-Type-Options': 'nosniff',
        }),
      );
    }
    if (route == playerOAuthCallbackPath) {
      return playerOAuthCallback(request.method);
    }
    if (route == '/.well-known/devolve-hosting') {
      return _data({
        'service': 'devolve-game-cdn',
        'version': 1,
        'origins': {
          'gateway': env.text('GAME_ORIGIN') ?? url.origin,
          if (hasPublisher) 'publisher': publisher.origin,
          'appview': ?_appview?.origin,
          'storagePds': ?env.text('STORAGE_PDS_ORIGIN'),
          'realtime': _realtimeOrigin.origin,
        },
        'services': [
          'physics',
          if (_workers) 'stateless-worker',
          if (_worldWorkers) 'stateful-worker',
        ],
      });
    }
    if (route == _callbackPath) {
      if (request.method != 'GET') return _unavailable(405);
      return _agentCallback(url, hasPublisher ? publisher : null);
    }
    if (route == '/player.js' || route == '/player-frame.js') {
      final assets = env.binding<_Assets>('PLAYER_ASSETS')!;
      final file = await assets.fetch(request).toDart;
      final headers = web.Headers(file.headers);
      final version = env.text('PLAYER_VERSION');
      if (file.status == 200 &&
          version != null &&
          _hex64.hasMatch(version) &&
          url.query == 'v=$version') {
        headers.set('Cache-Control', _immutableCache['Cache-Control']!);
      }
      if (route == '/player-frame.js') {
        headers
          ..set('Access-Control-Allow-Origin', '*')
          ..set('Cross-Origin-Resource-Policy', 'cross-origin');
      }
      return web.Response(
        file.body,
        web.ResponseInit(status: file.status, headers: headers),
      );
    }

    final match = _launch.firstMatch(route);
    if (match == null) return _unavailable(404);
    final kind = match[1]!, actor = match[2]!, key = match[3]!;
    final did = actor.startsWith('did:web:') ? actor : 'did:plc:$actor';
    if (!validDid(did) ||
        (kind == 'g'
            ? !isGameKey(key)
            : !buildKey.hasMatch(key)))
      return _unavailable(404);
    var tail = match[4]!, instance = key;
    if (kind == 'b' && tail.startsWith('preview/')) {
      final preview = _preview.firstMatch(tail);
      if (preview == null || !isGameKey(preview[1]!)) return _unavailable(404);
      instance = '${preview[1]}/$key';
      tail = preview[2]!;
    }
    final pinned = kind == 'g' ? _pinned.firstMatch(tail) : null;
    if (pinned != null) tail = pinned[2]!;
    final readiness =
        tail == 'readiness.json' && kind == 'b' && instance.contains('/');
    final replay =
        pinned != null &&
            tail.startsWith('replay/') &&
            _hex64.hasMatch(tail.substring(7))
        ? tail.substring(7)
        : null;
    final inventory = tail == 'release.json';
    final playerOAuth = kind == 'g' && tail == 'oauth-client.json';
    final agent =
        tail == 'agent/instructions' || tail == 'agent/oauth-client.json';
    var path = '';
    if (tail.isNotEmpty &&
        !agent &&
        !playerOAuth &&
        !inventory &&
        !readiness &&
        replay == null) {
      if (!tail.startsWith('files/')) return _unavailable(404);
      try {
        path = Uri.decodeComponent(tail.substring(6));
      } catch (_) {
        return _unavailable(400);
      }
      if (!pathOK(path)) return _unavailable(404);
    }

    final appview = _appview;
    if (appview == null) return _unavailable(503);
    try {
      final game = kind == 'g' ? 'at://$did/$catalogCollection/$key' : null;
      final moderation = await _isBlocked(appview, did, game: game);
      if (moderation.blocked) return _unavailable(451);
      // Whether the shell may report play events, carried on the call just
      // made. The setting is the operator's, not the publisher's: the
      // gateway decides it per request, and the shell's telemetry is absent
      // entirely rather than prevented after the fact.
      final browserReporting = moderation.browserReporting;
      final scope = '$kind/$did/$instance', archive = _archive;
      var releaseKey = pinned?[1] ?? key;
      final retained = pinned == null
          ? null
          : jsObject(archive?.get(scope, releaseKey));
      if (pinned != null && retained == null) return _unavailable(404);

      var storageDid = did;
      String? listingName;
      String? storagePds;
      Object? expected;
      if (retained != null) {
        final target = parseBuildUri(_object(retained['release'])?['uri']);
        if (target == null || target.key != releaseKey)
          return _unavailable(404);
        storageDid = target.did;
      } else if (kind == 'g') {
        final catalogPds = await publisherPds(did, _transport);
        // Only reuse a PDS response if AppView independently observed the
        // same record. A missing hint (including a delist) forces a fresh read.
        final hint = moderation.catalogCid;
        final listingKey = '${url.origin}/.devolve-cache/v1/catalog/$did/$key';
        final hit = hint == null ? null : await cache.get(listingKey);
        Json? listing;
        if (hit != null) {
          final cached = object(jsonDecode((await hit.text().toDart).toDart));
          if (cached['cid'] == hint && cached['pds'] == catalogPds)
            listing = cached;
        }
        if (listing == null) {
          listing = await _record(catalogPds, did, catalogCollection, key);
          if (hint != null && listing?['cid'] == hint) {
            await cache.put(
              listingKey,
              utf8.encode(jsonEncode({...listing!, 'pds': catalogPds})),
              const Duration(seconds: 30),
            );
          }
        }
        final name = _object(listing?['value'])?['name'];
        if (name is String && name.isNotEmpty && utf8.encode(name).length <= 64)
          listingName = name;
        final ref = _object(_object(listing?['value'])?['build']);
        final target = parseBuildUri(ref?['uri']);
        expected = ref?['cid'];
        if (target == null || !validRecordCid(expected))
          return _unavailable(404);
        storageDid = target.did;
        releaseKey = target.key;
        if (storageDid == did) storagePds = catalogPds;
      }
      if (storageDid != did &&
          (await _isBlocked(appview, storageDid)).blocked) {
        return _unavailable(451);
      }
      if (replay != null) {
        final after = int.tryParse(url.queryParameters['after'] ?? '-1');
        if (after == null || after < -1 || after > 9007199254740991) {
          return _unavailable(400);
        }
        final rows = archive!.replay(scope, releaseKey, replay, after).toDart;
        return _data({
          'receipts': [for (final row in rows) jsObject(row)],
        });
      }
      final release = retained == null
          ? await _release(url, storageDid, releaseKey, expected, storagePds)
          : _object(retained['release']);
      if (release == null) return _unavailable(404);
      final manifest = object(release['value']);
      if (retained != null && manifestKey(manifest) != releaseKey)
        return _unavailable(404);
      final cid = release['cid'] as String,
          worker = _object(manifest['worker']);
      final files = _files(manifest['files']);
      final base = retained == null
          ? gameUrl(url, 'b', storageDid, releaseKey)
          : gameUrl(url, 'g', did, key).resolve('at/$releaseKey/');

      final catalog = kind == 'g' ? gameUrl(url, 'g', did, key) : null;
      final oauthBase = pinned == null ? catalog : base;
      final oauthClient = oauthBase?.resolve('oauth-client.json');
      if (playerOAuth) {
        if (url.hasQuery ||
            oauthClient == null ||
            oauthClient.path != url.path) {
          return _unavailable(404);
        }
        return playerOAuthMetadata(
          oauthClient,
          appview,
          manifest['name'] as String? ?? listingName ?? 'Devolve game',
          playerRecordCollections(manifest),
          request.method,
        );
      }

      if (readiness) {
        if (worker != null &&
            !await invoke.validateBuild(
              env,
              storageDid,
              releaseKey,
              cid,
              _transport,
            )) {
          return _unavailable(503);
        }
        // Warm through the normal verified cache, without executing game code.
        // Only the entry and declared critical files are part of readiness.
        final critical =
            _object(manifest['startup'])?['critical'] as List? ?? const [];
        final paths = [manifest['entry'] as String, ...critical.cast<String>()];
        final probe = web.Request(url.toString().toJS);
        for (var start = 0; start < paths.length; start += 3) {
          await Future.wait(
            paths.skip(start).take(3).map((path) async {
              final response = await _serveFile(
                probe,
                _file(files, path)!,
                storageDid,
                storagePds,
                null,
                scope,
                releaseKey,
              );
              await response.body?.cancel().toDart;
            }),
          );
        }
        return _data({
          'warmed': paths.length,
          'release': cid,
          'missing': const <String>[],
          'needsReferee': false,
        });
      }
      if (agent) {
        final action = _object(manifest['agent']);
        if (action == null) return _unavailable(404);
        if (!hasPublisher) return _unavailable(503);
        return _agent(
          base,
          action,
          tail,
          did,
          request.method,
          publisher.origin,
        );
      }

      if (inventory) {
        return _data({
          'build': {'uri': release['uri'], 'cid': cid},
          'entry': manifest['entry'],
          'startup': ?manifest['startup'],
          'services': manifest['services'] ?? [],
          'worker': ?worker,
          'agent': ?manifest['agent'],
          'files': [
            for (final item in files)
              {'path': item['path'], 'blob': item['blob']},
          ],
          'cid': cid,
        });
      }
      if (path.isEmpty) {
        final assets = base.resolve('files/');
        final requested = url.queryParameters['page'];
        final page = requested == null || requested.isEmpty
            ? manifest['entry'] as String
            : requested;
        if (!_html.hasMatch(page) || _file(files, page) == null)
          return _unavailable(404);
        final action = hasPublisher ? _object(manifest['agent']) : null;
        final deferred = (_object(manifest['startup'])?['deferred'] as List?)
            ?.toSet();
        return gameShell({
          if (deferred != null && deferred.isNotEmpty)
            'deferred': jsonEncode({
              for (final file in files)
                if (deferred.contains(file['path']))
                  file['path'] as String: _cid(file),
            }),
          if (deferred != null && pinned == null && catalog != null)
            'catalog-assets': catalog.resolve('files/').toString(),
          'playerVersion': env.text('PLAYER_VERSION'),
          'scope': scope,
          'appview': _appview?.origin,
          'oauth-client': oauthClient?.toString(),
          'realtime-origin': _realtimeOrigin.origin,
          'entry': assets.resolve(page).toString(),
          if (page == manifest['entry'] && manifest['startup'] != null)
            'startup': jsonEncode({
              for (final k in ['critical', 'preload'])
                k: ?manifest['startup'][k],
            }),
          'assets': assets.toString(),
          'agent': action == null
              ? null
              : {
                  'label': action['label'],
                  'url':
                      (kind == 'g' && retained == null && storageDid != did
                              ? gameUrl(url, 'g', did, key)
                              : base)
                          .resolve('agent/instructions')
                          .toString(),
                },
          'worker': worker != null && _workers ? cid : null,
          'matchUrl':
              kind == 'g' &&
                  (retained != null || archive?.get(scope, releaseKey) != null)
              ? gameUrl(
                  url,
                  'g',
                  did,
                  key,
                ).resolve('at/$releaseKey/').toString()
              : null,
          if (worker?['world'] != null && _worldWorkers)
            'roomOrigin': _realtimeOrigin.origin,
          'publisherOrigin': env.text('PUBLISHER_ORIGIN'),
          'requestMethod': request.method,
          // Play analytics count published catalog launches only. A direct
          // build route (kind 'b') has no catalog URI and so no report.
          // `data-game` is also what the shell sends as the OAuth `game`
          // hint, so it stays; `data-build-cid` exists only for telemetry
          // and is what `browserReporting: false` withholds. The shell
          // requires both attributes to start, and posts nothing without.
          'game': game,
          'buildCid': browserReporting && game != null ? cid : null,
        });
      }
      final file = _file(files, path);
      // Stable URLs are usable only for the exact bytes still declared at
      // this path. An older open frame can fall back to its pinned build.
      final requestedCid = kind == 'g' && pinned == null
          ? url.queryParameters['devolve-cid']
          : null;
      if (requestedCid != null &&
          (file == null || _cid(file) != requestedCid)) {
        return web.Response(null, responseOptions(404, _cors));
      }
      if (file == null) return _unavailable(404);
      return await _serveFile(
        request,
        file,
        storageDid,
        storagePds,
        retained == null ? null : archive,
        scope,
        releaseKey,
        contentAddressed: requestedCid != null,
      );
    } on BlobUnavailable catch (error) {
      return _unavailable(error.status);
    } catch (error) {
      _log('Game release unavailable', error.toString());
      return _unavailable(502);
    }
  }

  Future<web.Response> _serveFile(
    web.Request request,
    Json file,
    String did,
    String? pds,
    ReleaseArchiveStore? archive,
    String scope,
    String release, {
    bool contentAddressed = false,
  }) async {
    final cid = _cid(file), size = _size(file);
    final immutable =
        contentAddressed || scope.startsWith('b/') || archive != null;
    final headers = {
      'Access-Control-Allow-Origin': '*',
      ...(immutable ? _immutableCache : _noCache),
      if (immutable) 'ETag': 'W/"$cid"',
      'Content-Type': releaseContentType(file['path'] as String),
      'Content-Length': '$size',
      'X-Content-Type-Options': 'nosniff',
      'X-Robots-Tag': 'noindex, nofollow',
      'Cross-Origin-Opener-Policy': 'same-origin',
      'Cross-Origin-Embedder-Policy': 'require-corp',
      'Referrer-Policy': 'no-referrer',
      'Cross-Origin-Resource-Policy': 'cross-origin',
      'Content-Security-Policy':
          "sandbox allow-scripts allow-pointer-lock; frame-ancestors 'none'; object-src 'none'; form-action 'none'; base-uri 'none'",
      'Origin-Agent-Cluster': '?1',
    };
    headers['Accept-Ranges'] = 'bytes';
    if (request.method == 'HEAD')
      return web.Response(null, responseOptions(200, headers));
    final range = requestedRange(request, size);
    if (range != null) {
      if (range.start >= range.end) {
        return web.Response(
          null,
          responseOptions(416, {..._cors, 'Content-Range': 'bytes */$size'}),
        );
      }
      headers['Content-Range'] = 'bytes ${range.start}-${range.end - 1}/$size';
      headers['Content-Length'] = '${range.end - range.start}';
      headers['Access-Control-Expose-Headers'] = 'Content-Range, Accept-Ranges';
    }
    final status = range == null ? 200 : 206;
    if (archive != null && !archive.hasStream) {
      final bytes = archive.bytes(scope, release, cid)?.toDart;
      if (bytes == null || bytes.length != size || fileCid(bytes) != cid) {
        return _unavailable(502);
      }
      final selected = range == null
          ? bytes
          : Uint8List.sublistView(bytes, range.start, range.end);
      return web.Response(selected.toJS, responseOptions(status, headers));
    }
    final cacheKey =
        "${Uri.parse(request.url).origin}/.devolve-cache/v1/blob/$cid";
    // Share only verified content. Admission, headers and body streams belong
    // to each request, including aliases that resolve to the same blob.
    Future<web.Response> download() async {
      if (archive != null) return archive.stream(scope, release, cid).toDart;
      final origin = pds ?? await publisherPds(did, _transport);
      return _rpc(origin, 'com.atproto.sync.getBlob', {
        'did': did,
        'cid': cid,
      }, timeoutMs: size > blueskyMaxBlobBytes ? 120000 : 30000);
    }

    final body = range == null
        ? await cache.blob(cacheKey, cid, size, download)
        : await cache.rangeBlob(cacheKey, cid, size, download, range);
    return web.Response(body, responseOptions(status, headers));
  }
}

// The CLI polls the publisher for the result. Only a locally generated receipt
// should run on the game origin, regardless of what the publisher returns.
Future<web.Response> _agentCallback(Uri url, Uri? publisher) async {
  web.Response receipt(int status, String text) => web.Response(
    text.toJS,
    responseOptions(status, {
      ..._noCache,
      'Content-Type': 'text/plain; charset=utf-8',
      'Content-Security-Policy': "default-src 'none'; frame-ancestors 'none'",
      'Referrer-Policy': 'no-referrer',
      'X-Content-Type-Options': 'nosniff',
    }),
  );

  const unavailable = 'Could not deliver the authorization response.';
  if (publisher == null) return receipt(503, unavailable);
  final fields = <String, String>{};
  const invalid = 'Invalid authorization response.';
  try {
    final params = url.queryParametersAll;
    for (final name in ['state', 'iss', 'code', 'error']) {
      final values = params[name];
      if (values == null) continue;
      if (values.length != 1 || values.single.isEmpty) {
        return receipt(400, invalid);
      }
      fields[name] = values.single;
    }
  } on FormatException {
    return receipt(400, invalid);
  }
  final denied = fields.containsKey('error');
  if (!fields.containsKey('state') ||
      fields.containsKey('code') == denied ||
      (!denied && !fields.containsKey('iss'))) {
    return receipt(400, invalid);
  }

  try {
    final response = await fetchWithoutRedirects(
      publisher.resolve(_callbackPath).replace(queryParameters: fields),
      web.RequestInit(
        cache: 'no-store',
        credentials: 'omit',
        signal: web.AbortSignal.timeout(10000),
      ),
    );
    await response.body?.cancel().toDart;
    if (!response.ok) {
      return receipt(
        response.status >= 400 ? response.status : 502,
        unavailable,
      );
    }
  } catch (_) {
    // A transport error may contain the callback URL and authorization code.
    return receipt(502, unavailable);
  }
  return receipt(
    200,
    denied
        ? 'Authorization declined. You can close this window.'
        : 'Response received. Return to the publisher CLI to continue.',
  );
}

web.Response _agent(
  Uri base,
  Json action,
  String route,
  String did,
  String method,
  String publisher,
) {
  final client = base.resolve('agent/oauth-client.json');
  final metadata = route.endsWith('.json');
  final String body;
  if (metadata) {
    body = jsonEncode({
      'client_id': client.toString(),
      'client_name': "${action['label']} · $did",
      'client_uri': base.toString(),
      'application_type': 'web',
      'redirect_uris': [base.resolve(_callbackPath).toString()],
      'grant_types': ['authorization_code', 'refresh_token'],
      'response_types': ['code'],
      'token_endpoint_auth_method': 'none',
      'dpop_bound_access_tokens': true,
      'scope': [
        'atproto',
        'repo:${action['collection']}?action=create',
        for (final type in action['blobTypes'] as List) 'blob:$type',
      ].join(' '),
    });
  } else {
    final name = (action['instructions'] as String)
        .split('/')
        .map(Uri.encodeComponent)
        .join('/');
    final instructions = base.resolve('files/$name');
    body = [
      action['label'],
      'Published by $did',
      '',
      'Read the game developer’s design instructions at $instructions',
      'Prepare the record and files in your workspace, then follow the Devolve publishing instructions at $publisher/agents/publish/instructions.txt',
      'Use this release’s OAuth client URL: $client',
      "The record collection is ${action['collection']}. Return the published URI and CID to the player.",
    ].join('\n');
  }
  return web.Response(
    (method == 'HEAD' ? null : body)?.toJS,
    responseOptions(200, {
      ..._cors,
      'X-Content-Type-Options': 'nosniff',
      'Content-Type': metadata
          ? 'application/json'
          : 'text/plain; charset=utf-8',
    }),
  );
}
