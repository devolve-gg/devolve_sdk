import 'dart:convert';
import 'dart:typed_data';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:sqlite3/sqlite3.dart';

/// Metadata shared by status and publication. Legacy previews lack a draft ID.
final class SavedPreview {
  SavedPreview._(Json row)
    : draftId = row['draft_id'] as String?,
      release = row['release'] as String,
      cid = row['cid'] as String?,
      buildDid = row['build_did'] as String,
      hostedPds = row['hosted_pds'] as String?;

  final String release, buildDid;
  final String? draftId, cid, hostedPds;
}

typedef SavedDraft = ({
  SavedPreview preview,
  String? captureId,
  Json reference,
  ReleaseListingManifest listing,
});

/// Each installation has its own database. Bind the reviewed listing to its
/// exact build, catalog owner, expected previous catalog CID and capture.
final class DraftStore {
  DraftStore(this.db);
  final Database db;

  List<Json> list(String owner, {String? game, required Uri gateway}) {
    final rows = db.select(
      'SELECT * FROM previews WHERE owner=? AND draft_id IS NOT NULL '
      '${game == null ? "" : "AND game=? "}ORDER BY rowid DESC',
      [owner, ?game],
    );
    return rows.map((row) {
      if (row['draft_id'] != _id(row)) {
        throw const PublishingException(
          'A saved draft changed. Run preview again.',
        );
      }
      final listing = object(
        object(jsonDecode(row['snapshot'] as String))['listing'],
      );
      final url = gameUrl(
        gateway,
        'b',
        row['build_did'] as String,
        row['release'] as String,
      );
      return <String, dynamic>{
        'draftId': row['draft_id'],
        'gameRkey': row['game'],
        'release': row['release'],
        'name': ?listing['name'],
        'version': ?listing['version'],
        'preview': url.resolve('preview/${row['game']}/').toString(),
      };
    }).toList();
  }

  SavedPreview? latest(String owner, String game) {
    final row = db.select(
      'SELECT release, cid, build_did, hosted_pds, draft_id FROM previews '
      'WHERE owner=? AND game=? ORDER BY rowid DESC LIMIT 1',
      [owner, game],
    ).firstOrNull;
    return row == null ? null : SavedPreview._(row);
  }

  static String _id(Json row) => hashJson([
    'draft-v1',
    row['owner'],
    row['game'],
    row['release'],
    row['cid'],
    row['previous'],
    row['build_did'],
    row['hosted_pds'],
    row['capture_id'],
    row['snapshot'],
  ]);

  String save({
    required String owner,
    required String game,
    required String release,
    required String cid,
    required String? previous,
    required String buildDid,
    required String? hostedPds,
    required String? captureId,
    required ReleaseBuild build,
  }) {
    final snapshot = ListingSnapshot.capture(build);
    final row = <String, dynamic>{
      'owner': owner,
      'game': game,
      'release': release,
      'cid': cid,
      'previous': previous,
      'build_did': buildDid,
      'hosted_pds': hostedPds,
      'capture_id': captureId,
      'snapshot': jsonEncode(snapshot.toJson()),
    };
    final id = _id(row);
    db.execute('BEGIN IMMEDIATE');
    try {
      for (final asset in snapshot.assets.entries) {
        db.execute(
          'INSERT INTO preview_assets(cid,bytes) VALUES(?,?) '
          'ON CONFLICT(cid) DO UPDATE SET bytes=excluded.bytes WHERE bytes<>excluded.bytes',
          [asset.value, build.files[asset.key]!],
        );
      }
      // Repeating an identical preview can only move the same snapshot to
      // the top of status. Different listing fields always produce a new ID.
      db.execute(
        'INSERT OR REPLACE INTO previews(owner,game,release,cid,previous,build_did,hosted_pds,capture_id,snapshot,draft_id) VALUES(?,?,?,?,?,?,?,?,?,?)',
        [...row.values, id],
      );
      db.execute('COMMIT');
      return id;
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  Future<SavedDraft> load(
    String owner,
    String target, {
    String? game,
    String? captureId,
  }) async {
    final uri = parseBuildUri(target);
    final key = uri?.key ?? target;
    final byId = RegExp(r'^[0-9a-f]{64}$').hasMatch(key);
    if (!byId && !buildKey.hasMatch(key)) {
      throw const PublishingException(
        'Supply a draft ID, release ID or build AT URI.',
      );
    }
    final rows = db.select(
      [
        'SELECT * FROM previews WHERE owner=? AND draft_id IS NOT NULL',
        byId ? 'AND draft_id=?' : 'AND release=?',
        if (game != null) 'AND game=?',
        if (uri != null) 'AND build_did=?',
        if (captureId != null) 'AND capture_id=?',
        'LIMIT 2',
      ].join(' '),
      [owner, key, ?game, ?uri?.did, ?captureId],
    );
    if (rows.length != 1) {
      throw PublishingException(
        rows.isEmpty
            ? 'No saved listing matches. Run preview again and use the returned draftId.'
            : 'Multiple previews match. Publish the exact draftId returned by preview.',
      );
    }
    final row = rows.single;
    const damaged = PublishingException(
      'The saved preview changed or is incomplete. Run preview again.',
    );
    if (row['draft_id'] != _id(row)) throw damaged;
    final ReleaseListingManifest? listing;
    try {
      listing = await ListingSnapshot.restore(
        object(jsonDecode(row['snapshot'] as String)),
        (cid) =>
            db.select(
                  'SELECT bytes FROM preview_assets WHERE cid=? AND length(bytes)<=?',
                  [cid, maxScreenshotBytes],
                ).firstOrNull?['bytes']
                as Uint8List?,
      );
    } on FormatException {
      throw damaged;
    }
    if (listing == null || listing.name == null) {
      throw const PublishingException(
        'Declare "name" in devolve.json and run preview again before publishing.',
      );
    }
    return (
      preview: SavedPreview._(row),
      captureId: row['capture_id'] as String?,
      reference: {
        for (final field in ['game', 'release', 'build_did', 'cid', 'previous'])
          field: row[field],
      },
      listing: listing,
    );
  }
}
