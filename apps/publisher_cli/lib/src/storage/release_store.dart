import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:sqlite3/sqlite3.dart';

import '../failure.dart';

/// A listing CID identifies a particular publication, including its version
/// label. The same build may appear under several games or storage accounts.
final class Publication {
  Publication(
    this.listingCid,
    this.uri,
    this.cid,
    this.version,
    this.observed,
  ) {
    if (!validRecordCid(listingCid) ||
        !validRecordCid(cid) ||
        parseBuildUri(uri) == null ||
        (version?.length ?? 0) > 32) {
      throw const CliFailure('state', 'Invalid publication reference.');
    }
  }

  final String listingCid, uri, cid, observed;
  final String? version;
  late final target = parseBuildUri(uri)!;

  String _checksum(String owner, String game) => hashJson([
    'publication-v1',
    owner,
    game,
    listingCid,
    uri,
    cid,
    version,
    observed,
  ]);

  Json report(String? current) => {
    'release': target.key,
    'listingCid': listingCid,
    'current': listingCid == current,
    'version': ?version,
    'build': {'uri': uri, 'cid': cid},
    'observedAt': observed,
  };
}

final class ReleaseStore {
  ReleaseStore(this._db);
  final Database _db;

  void remember(
    String owner,
    String game,
    String listingCid,
    Json build,
    String? version,
  ) {
    final publication = Publication(
      listingCid,
      build['uri'] as String,
      build['cid'] as String,
      version,
      DateTime.now().toUtc().toIso8601String(),
    );
    _db.execute(
      '''
      INSERT OR IGNORE INTO publications
        (owner,game,listing_cid,build_uri,build_cid,version,observed,checksum)
        VALUES(?,?,?,?,?,?,?,?)
    ''',
      [
        owner,
        game,
        listingCid,
        publication.uri,
        publication.cid,
        version,
        publication.observed,
        publication._checksum(owner, game),
      ],
    );
  }

  List<Publication> history(String owner, String game, String? current) {
    final rows = _db.select(
      '''
      SELECT * FROM publications WHERE owner=? AND game=?
      ORDER BY (listing_cid=?) DESC, rowid DESC
    ''',
      [owner, game, current],
    );
    return rows.map((row) {
      final publication = Publication(
        row['listing_cid'] as String,
        row['build_uri'] as String,
        row['build_cid'] as String,
        row['version'] as String?,
        row['observed'] as String,
      );
      if (publication._checksum(owner, game) != row['checksum']) {
        throw const CliFailure(
          'state',
          'Local publication history has been altered.',
        );
      }
      return publication;
    }).toList();
  }

  Publication find(String owner, String game, String target) {
    final matches = history(owner, game, null)
        .where((item) => item.listingCid == target || item.target.key == target)
        .toList();
    if (matches.isEmpty) {
      throw const CliFailure(
        'invalid_input',
        'No publication matches this game and account. Choose a release from devolve releases.',
      );
    }
    final first = matches.first;
    if (matches.any(
      (item) =>
          item.uri != first.uri ||
          item.cid != first.cid ||
          item.version != first.version,
    )) {
      throw const CliFailure(
        'invalid_input',
        'Multiple publications match. Use the exact listingCid from devolve releases.',
      );
    }
    return first;
  }

  /// A linked account may live in an installation-specific DID directory.
  /// Only reuse the configured origin for a matching local preview.
  String? hostedOrigin(
    String owner,
    String game,
    Publication item,
    Uri? linkedPds,
  ) {
    if (linkedPds == null) return null;
    final match = _db.select(
      '''
      SELECT 1 FROM previews WHERE owner=? AND game=? AND release=?
        AND build_did=? AND cid=? AND hosted_pds=? LIMIT 1
    ''',
      [
        owner,
        game,
        item.target.key,
        item.target.did,
        item.cid,
        linkedPds.origin,
      ],
    );
    return match.isEmpty ? null : linkedPds.origin;
  }
}
