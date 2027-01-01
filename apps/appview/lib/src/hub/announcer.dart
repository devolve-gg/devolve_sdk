/// Posts an `app.bsky.feed.post` announcement via a configured AT Protocol
/// account whenever a newly published `gg.devolve.game.catalog` record enters
/// [GameDirectory] and survives the configured grace window.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:atproto_oauth_client/http_utils.dart' show readBoundedStream;
import 'package:devolve_oauth/devolve_oauth.dart' show SafeHttpClient;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'directory.dart';
import 'jetstream.dart';

export 'directory.dart' show slugifyGameName;

/// Builds an `app.bsky.feed.post` record with exact UTF-8 byte-offset facets
/// (`#mention` + `#link`) and an `app.bsky.embed.external` link card.
Map<String, dynamic> buildAnnouncementPost({
  required String gameName,
  required String tagline,
  required String publisherDid,
  required String publisherHandle,
  required String playUrl,
  required DateTime createdAt,
  Map<String, dynamic>? thumbBlob,
}) {
  const maxGraphemes = 300;
  final cleanHandle = publisherHandle.replaceFirst(RegExp(r'^@'), '').trim();
  final cleanUrl = playUrl.trim();
  final cleanTagline = tagline.replaceAll(RegExp(r'\s+'), ' ').trim();

  // Ensure title fits comfortably alongside handle and link within 300 chars.
  final suffixReserved =
      (cleanHandle.isNotEmpty ? ' by @$cleanHandle'.runes.length : 0) +
      cleanUrl.runes.length +
      16;
  final maxTitleRunes = max(20, maxGraphemes - suffixReserved);
  var cleanTitle = gameName.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (cleanTitle.runes.length > maxTitleRunes) {
    cleanTitle =
        '${String.fromCharCodes(cleanTitle.runes.take(maxTitleRunes - 1))}…';
  }

  final buf = StringBuffer();
  var utf8Len = 0;
  final facets = <Map<String, dynamic>>[];

  void append(String part) {
    buf.write(part);
    utf8Len += utf8.encode(part).length;
  }

  append('New game: $cleanTitle');
  if (cleanHandle.isNotEmpty && publisherDid.startsWith('did:')) {
    append(' by ');
    final mentionText = '@$cleanHandle';
    final start = utf8Len;
    append(mentionText);
    facets.add({
      'index': {'byteStart': start, 'byteEnd': utf8Len},
      'features': [
        {
          r'$type': 'app.bsky.richtext.facet#mention',
          'did': publisherDid,
        },
      ],
    });
  }

  final usedRunes = buf.toString().runes.length + 2 + cleanUrl.runes.length;
  final remainingForTagline = maxGraphemes - usedRunes - 2;
  if (cleanTagline.isNotEmpty && remainingForTagline >= 12) {
    var summary = cleanTagline;
    if (summary.runes.length > remainingForTagline) {
      summary =
          '${String.fromCharCodes(summary.runes.take(remainingForTagline - 1)).trimRight()}…';
    }
    append('\n\n$summary');
  }

  append('\n\n');
  final linkStart = utf8Len;
  append(cleanUrl);
  facets.add({
    'index': {'byteStart': linkStart, 'byteEnd': utf8Len},
    'features': [
      {
        r'$type': 'app.bsky.richtext.facet#link',
        'uri': cleanUrl,
      },
    ],
  });

  final cardDescription = cleanTagline.isNotEmpty
      ? cleanTagline
      : (cleanHandle.isNotEmpty
            ? 'Play $cleanTitle by @$cleanHandle in your browser.'
            : 'Play $cleanTitle in your browser.');

  return {
    r'$type': 'app.bsky.feed.post',
    'text': buf.toString(),
    'facets': facets,
    'embed': {
      r'$type': 'app.bsky.embed.external',
      'external': {
        'uri': cleanUrl,
        'title': cleanTitle,
        'description': cardDescription,
        'thumb': ?thumbBlob,
      },
    },
    'langs': const ['en'],
    'createdAt': createdAt.toUtc().toIso8601String(),
  };
}

final class _PdsSession {
  const _PdsSession({required this.did, required this.accessJwt});
  final String did;
  final String accessJwt;
}

/// Drains [GameDirectory.pendingAnnouncements] and publishes Bluesky posts.
final class CatalogAnnouncer {
  CatalogAnnouncer({
    required this.directory,
    required this.resolver,
    required Uri pdsUrl,
    required this.identifier,
    required this.appPassword,
    required Uri siteUrl,
    this.graceWindow = const Duration(seconds: 60),
    this.pollInterval = const Duration(seconds: 15),
    this.allowPrivateNetwork = false,
    this.log,
    http.Client? httpClient,
    DateTime Function()? now,
  }) : pdsOrigin = pdsUrl.toString().replaceFirst(RegExp(r'/$'), ''),
       siteOrigin = siteUrl.toString().replaceFirst(RegExp(r'/$'), ''),
       _ownsClient = httpClient == null,
       _client =
           httpClient ?? (allowPrivateNetwork ? IOClient() : SafeHttpClient()),
       _now = now ?? DateTime.now;

  final GameDirectory directory;
  final DidIdentityResolver resolver;
  final String pdsOrigin;
  final String identifier;
  final String appPassword;
  final String siteOrigin;
  final Duration graceWindow;
  final Duration pollInterval;
  final bool allowPrivateNetwork;
  final void Function(String message)? log;

  final http.Client _client;
  final bool _ownsClient;
  final DateTime Function() _now;

  static const int _maxThumbBytes = 950 * 1024;
  static const int _maxAttempts = 5;

  Timer? _periodicTimer;
  Timer? _wakeTimer;
  bool _stopped = true;
  Future<void> _activeDrain = Future<void>.value();
  _PdsSession? _session;
  int _announcedCount = 0;

  int get announcedCount => _announcedCount;

  void start({bool skipPreexisting = true}) {
    if (!_stopped) return;
    _stopped = false;
    if (skipPreexisting) {
      directory.markPreexistingAnnouncements();
    }
    directory.onNewGameQueued = scheduleDrain;
    _periodicTimer = Timer.periodic(pollInterval, (_) => unawaited(drainNow()));
    scheduleDrain();
  }

  void scheduleDrain() {
    if (_stopped) return;
    _wakeTimer?.cancel();
    final delay = graceWindow <= Duration.zero
        ? Duration.zero
        : graceWindow + const Duration(milliseconds: 50);
    _wakeTimer = Timer(delay, () => unawaited(drainNow()));
  }

  Future<void> stop() async {
    _stopped = true;
    if (directory.onNewGameQueued == scheduleDrain) {
      directory.onNewGameQueued = null;
    }
    _periodicTimer?.cancel();
    _periodicTimer = null;
    _wakeTimer?.cancel();
    _wakeTimer = null;
    await _activeDrain.catchError((Object _) {});
    if (_ownsClient) {
      _client.close();
    }
  }

  Future<void> drainNow() {
    if (_stopped) return _activeDrain;
    _activeDrain = _activeDrain
        .then((_) => _drainBatch())
        .catchError((Object error) {
          log?.call('announcer: drain error: $error');
        });
    return _activeDrain;
  }

  Future<void> _drainBatch() async {
    if (_stopped) return;
    final now = _now().toUtc();
    final readyBefore = now.subtract(graceWindow);
    final pending = directory.pendingAnnouncements(
      readyBefore: readyBefore,
      now: now,
      maxAttempts: _maxAttempts,
    );
    for (final game in pending) {
      if (_stopped) return;
      try {
        final postUri = await _announceOne(game, now);
        directory.markAnnounced(game.uri, postUri: postUri);
        _announcedCount++;
        log?.call('announcer: posted $postUri for ${game.uri}');
      } catch (error) {
        final retryDelay = Duration(seconds: 30);
        directory.recordAnnouncementFailure(
          game.uri,
          error: '$error',
          nextAttempt: _now().toUtc().add(retryDelay),
        );
        log?.call('announcer: failed for ${game.uri}: $error');
      }
    }
  }

  Future<String> _announceOne(DirectoryGame game, DateTime now) async {
    final handle = await resolver.canonicalHandle(game.did) ?? '';
    final rawSlug = slugifyGameName(game.name);
    final baseSlug = rawSlug.isNotEmpty ? rawSlug : game.rkey;
    final duplicateCount = directory.countGamesWithSlug(
      game.did,
      baseSlug,
      slugifyGameName,
    );
    final gameSegment = duplicateCount > 1
        ? '$baseSlug--${game.rkey}'
        : baseSlug;
    final actorSegment = handle.isNotEmpty ? handle : game.did;
    final playUrl =
        '$siteOrigin/play/${Uri.encodeComponent(actorSegment)}/${Uri.encodeComponent(gameSegment)}';

    var session = await _ensureSession();
    final thumbBlob = await _transferThumbBlob(game, session);

    final tagline = (game.record['tagline'] as String? ??
            game.record['description'] as String? ??
            '')
        .trim();
    final postRecord = buildAnnouncementPost(
      gameName: game.name.isNotEmpty ? game.name : game.rkey,
      tagline: tagline,
      publisherDid: game.did,
      publisherHandle: handle,
      playUrl: playUrl,
      createdAt: now,
      thumbBlob: thumbBlob,
    );

    var res = await _postJson(
      Uri.parse('$pdsOrigin/xrpc/com.atproto.repo.createRecord'),
      bearerToken: session.accessJwt,
      body: {
        'repo': session.did,
        'collection': 'app.bsky.feed.post',
        'record': postRecord,
      },
    );
    if (res.status == 400 || res.status == 401) {
      final errCode = res.json?['error'];
      if (errCode == 'ExpiredToken' || errCode == 'InvalidToken') {
        _session = null;
        session = await _ensureSession();
        res = await _postJson(
          Uri.parse('$pdsOrigin/xrpc/com.atproto.repo.createRecord'),
          bearerToken: session.accessJwt,
          body: {
            'repo': session.did,
            'collection': 'app.bsky.feed.post',
            'record': postRecord,
          },
        );
      }
    }
    if (res.status != 200 || res.json?['uri'] is! String) {
      throw StateError(
        'createRecord returned HTTP ${res.status}: ${res.json ?? ''}',
      );
    }
    return res.json!['uri'] as String;
  }

  String? _pickThumbCid(DirectoryGame game) {
    if (game.iconCid != null && game.iconCid!.isNotEmpty) {
      return game.iconCid;
    }
    final shots = game.record['screenshots'];
    if (shots is List) {
      for (final shot in shots) {
        if (shot is Map && shot['ref'] is Map) {
          final cid = (shot['ref'] as Map)[r'$link'];
          if (cid is String && cid.isNotEmpty) return cid;
        }
      }
    }
    return null;
  }

  Future<Map<String, dynamic>?> _transferThumbBlob(
    DirectoryGame game,
    _PdsSession session,
  ) async {
    final cid = _pickThumbCid(game);
    if (cid == null || game.source.isEmpty) return null;

    try {
      final blobUrl = Uri.parse(
        '${game.source.replaceFirst(RegExp(r'/$'), '')}/xrpc/com.atproto.sync.getBlob'
        '?did=${Uri.encodeQueryComponent(game.did)}'
        '&cid=${Uri.encodeQueryComponent(cid)}',
      );
      final getReq = http.Request('GET', blobUrl)..followRedirects = false;
      final getRes = await _client
          .send(getReq)
          .timeout(const Duration(seconds: 8));
      if (getRes.statusCode != 200) {
        await getRes.stream.drain<void>();
        return null;
      }
      final rawMime =
          (getRes.headers['content-type'] ?? '').split(';').first.trim().toLowerCase();
      if (!const {
        'image/png',
        'image/jpeg',
        'image/webp',
        'image/gif',
      }.contains(rawMime)) {
        await getRes.stream.drain<void>();
        return null;
      }
      final imageBytes = await readBoundedStream(
        getRes.stream,
        maxBytes: _maxThumbBytes,
        timeout: const Duration(seconds: 8),
      );
      if (imageBytes.isEmpty) return null;

      final uploadRes = await _uploadBlob(
        session.accessJwt,
        Uint8List.fromList(imageBytes),
        rawMime,
      );
      final blob = uploadRes?['blob'];
      return blob is Map ? Map<String, dynamic>.from(blob) : null;
    } catch (error) {
      log?.call('announcer: skipping thumb for ${game.uri}: $error');
      return null;
    }
  }

  Future<Map<String, dynamic>?> _uploadBlob(
    String accessJwt,
    Uint8List bytes,
    String mimeType,
  ) async {
    final req = http.Request(
      'POST',
      Uri.parse('$pdsOrigin/xrpc/com.atproto.repo.uploadBlob'),
    )
      ..followRedirects = false
      ..headers['Authorization'] = 'Bearer $accessJwt'
      ..headers['Content-Type'] = mimeType
      ..headers['Accept'] = 'application/json'
      ..bodyBytes = bytes;
    final res = await _client.send(req).timeout(const Duration(seconds: 10));
    final body = await readBoundedStream(
      res.stream,
      maxBytes: 64 * 1024,
      timeout: const Duration(seconds: 10),
    );
    if (res.statusCode != 200) return null;
    final parsed = jsonDecode(utf8.decode(body));
    return parsed is Map ? Map<String, dynamic>.from(parsed) : null;
  }

  Future<_PdsSession> _ensureSession() async {
    final existing = _session;
    if (existing != null) return existing;

    final res = await _postJson(
      Uri.parse('$pdsOrigin/xrpc/com.atproto.server.createSession'),
      body: {
        'identifier': identifier,
        'password': appPassword,
      },
    );
    final did = res.json?['did'];
    final jwt = res.json?['accessJwt'];
    if (res.status != 200 || did is! String || jwt is! String) {
      throw StateError('createSession failed with HTTP ${res.status}');
    }
    final created = _PdsSession(did: did, accessJwt: jwt);
    _session = created;
    return created;
  }

  Future<({int status, Map<String, dynamic>? json})> _postJson(
    Uri uri, {
    required Map<String, dynamic> body,
    String? bearerToken,
  }) async {
    final req = http.Request('POST', uri)
      ..followRedirects = false
      ..headers['Content-Type'] = 'application/json'
      ..headers['Accept'] = 'application/json'
      ..body = jsonEncode(body);
    if (bearerToken != null) {
      req.headers['Authorization'] = 'Bearer $bearerToken';
    }
    final res = await _client.send(req).timeout(const Duration(seconds: 10));
    final bytes = await readBoundedStream(
      res.stream,
      maxBytes: 128 * 1024,
      timeout: const Duration(seconds: 10),
    );
    Map<String, dynamic>? decoded;
    if (bytes.isNotEmpty) {
      try {
        final raw = jsonDecode(utf8.decode(bytes));
        if (raw is Map) decoded = Map<String, dynamic>.from(raw);
      } on FormatException {
        decoded = null;
      }
    }
    return (status: res.statusCode, json: decoded);
  }
}
