import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:atproto_oauth_client/http_utils.dart' show readBoundedStream;
import 'package:sqlite3/sqlite3.dart';

/// One namespace for the tags returned to renderers and sent to the purge API.
String _tag(String kind, String key) =>
    'play:$kind:${utf8.encode(key).map((b) => b.toRadixString(16).padLeft(2, '0')).join().toUpperCase()}';

typedef PurgeTags = Future<void> Function(List<String> tags);

/// The outbox lives beside the data being changed, including when the
/// directory and moderation databases are on separate volumes.
class PlayCacheInvalidator {
  PlayCacheInvalidator(this.directory, this.policy, this.send, {this.log}) {
    for (final db in {directory, policy}) {
      db.execute(
        'CREATE TABLE IF NOT EXISTS hub_play_purges (tag TEXT PRIMARY KEY, version BLOB NOT NULL)',
      );
    }
    directory.execute('''
      CREATE TABLE IF NOT EXISTS hub_play_handles (handle TEXT PRIMARY KEY, did TEXT NOT NULL);
      CREATE INDEX IF NOT EXISTS hub_play_handles_did ON hub_play_handles(did);
      CREATE TRIGGER IF NOT EXISTS hub_play_handle_transfer AFTER UPDATE OF did ON hub_play_handles
        WHEN NEW.did != OLD.did BEGIN ${_enqueue("'play:handle:' || hex(NEW.handle)")}; END;
    ''');
    String slug(String row) =>
        "'play:slug:' || hex($row.did || '/' || $row.slug)";
    final fields = [
      'name',
      'tagline',
      'description',
      'summary',
      'about',
      'playUrl',
      'cover',
      'icon',
      'thumbnail',
      'image',
      'screenshots',
    ];
    final changed = fields
        .map(
          (field) =>
              "json_extract(OLD.record, '\$.$field') IS NOT json_extract(NEW.record, '\$.$field')",
        )
        .join(' OR ');
    directory.execute('''
      CREATE TRIGGER IF NOT EXISTS hub_play_create AFTER INSERT ON hub_games WHEN NEW.gone=0
        BEGIN ${_enqueue(slug('NEW'))}; END;
      CREATE TRIGGER IF NOT EXISTS hub_play_update AFTER UPDATE ON hub_games
        WHEN NEW.gone != OLD.gone OR NEW.slug != OLD.slug OR NEW.source != OLD.source OR $changed
        BEGIN ${_enqueue(slug('OLD'))}; ${_enqueue(slug('NEW'))}; END;
      CREATE TRIGGER IF NOT EXISTS hub_play_delete AFTER DELETE ON hub_games WHEN OLD.gone=0
        BEGIN ${_enqueue(slug('OLD'))}; END;
    ''');
    for (final (operation, row) in [('INSERT', 'NEW'), ('DELETE', 'OLD')]) {
      policy.execute('''
        CREATE TRIGGER IF NOT EXISTS hub_play_block_$operation AFTER $operation ON moderation_blocks
        WHEN length(CAST($row.target AS BLOB)) BETWEEN 1 AND 480
        BEGIN ${_enqueue("'play:' || $row.kind || ':' || hex($row.target)")}; END;
      ''');
    }
  }

  final Database directory, policy;
  final PurgeTags send;
  final void Function(String)? log;
  Timer? _timer;
  Future<void>? _running;
  bool _stopped = true;
  int _failures = 0;

  static String _enqueue(String expression) =>
      'INSERT INTO hub_play_purges(tag, version) VALUES ($expression, randomblob(16)) '
      'ON CONFLICT(tag) DO UPDATE SET version=excluded.version';

  List<String> tagsFor({
    required String handle,
    required String did,
    required String game,
    required String slug,
  }) {
    if (handle.isNotEmpty) {
      directory.execute(
        'INSERT INTO hub_play_handles VALUES (?, ?) ON CONFLICT(handle) '
        'DO UPDATE SET did=excluded.did WHERE did<>excluded.did',
        [handle, did],
      );
    }
    return [
      _tag('did', did),
      _tag('game', game),
      _tag('slug', '$did/$slug'),
      if (handle.isNotEmpty) _tag('handle', handle),
    ];
  }

  void identityChanged(String did, String? handle) {
    // Identity streams include every user on the network. Only enqueue tags
    // for handles or publishers that could actually have a cached play page.
    directory.execute(
      '''
      INSERT INTO hub_play_purges(tag, version)
      SELECT 'play:did:' || hex(?), randomblob(16)
        WHERE EXISTS(SELECT 1 FROM hub_games WHERE did=? AND gone=0)
           OR EXISTS(SELECT 1 FROM hub_play_handles WHERE did=?)
      UNION ALL
      SELECT 'play:handle:' || hex(handle), randomblob(16) FROM hub_play_handles WHERE handle=?
      ON CONFLICT(tag) DO UPDATE SET version=excluded.version
    ''',
      [did, did, did, handle?.toLowerCase()],
    );
  }

  Future<void> drain() async {
    for (final db in {policy, directory}) {
      final rows = db.select(
        'SELECT tag, version FROM hub_play_purges ORDER BY rowid LIMIT 25',
      );
      if (rows.isEmpty) continue;
      await send([for (final row in rows) row['tag'] as String]);
      for (final row in rows) {
        // A second edit during delivery must survive this acknowledgement.
        db.execute('DELETE FROM hub_play_purges WHERE tag=? AND version=?', [
          row['tag'],
          row['version'],
        ]);
      }
    }
  }

  void start() {
    if (!_stopped) return;
    _stopped = false;
    _schedule(Duration.zero);
  }

  void _schedule(Duration delay) {
    _timer = Timer(delay, () {
      _running = () async {
        try {
          await drain();
          _failures = 0;
        } catch (e) {
          _failures = min(_failures + 1, 6);
          log?.call('Play-page purge pending, retrying: $e');
        } finally {
          if (!_stopped) _schedule(Duration(seconds: min(60, 2 << _failures)));
        }
      }();
    });
  }

  Future<void> close() async {
    _stopped = true;
    _timer?.cancel();
    await _running;
  }
}

/// Operator-configured tag purge endpoint. The destination is fixed at
/// startup, and bearer credentials are never forwarded through redirects.
PurgeTags? playCacheSender(Map<String, String> env) {
  final url = env['HUB_CACHE_PURGE_URL'], token = env['HUB_CACHE_PURGE_TOKEN'];
  if (url == null && token == null) return null;
  final uri = Uri.tryParse(url ?? '');
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment ||
      token == null ||
      token.trim().isEmpty) {
    throw const FormatException(
      'Configure HUB_CACHE_PURGE_URL (HTTPS) and HUB_CACHE_PURGE_TOKEN together.',
    );
  }
  return (tags) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      await (() async {
        final request = await client.postUrl(uri);
        request.followRedirects = false;
        request.headers.contentType = ContentType.json;
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
        request.write(jsonEncode({'tags': tags}));
        final response = await request.close();
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw StateError(
            'Purge service returned HTTP ${response.statusCode}.',
          );
        }
        if (response.statusCode == 204) return;
        final body = await readBoundedStream(
          response,
          maxBytes: 64 * 1024,
          timeout: const Duration(seconds: 8),
        );
        final result = jsonDecode(utf8.decode(body));
        if (result is! Map || result['success'] != true) {
          throw StateError('Purge was not acknowledged.');
        }
      })().timeout(const Duration(seconds: 12));
    } finally {
      client.close(force: true);
    }
  };
}
