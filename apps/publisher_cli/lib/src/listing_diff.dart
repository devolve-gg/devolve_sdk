import 'package:devolve_publishing/devolve_publishing.dart';

typedef ListingChange = ({String field, String summary});

String _quote(Object? value) {
  final text = value is String ? value : '';
  if (text.length <= 60) return '"$text"';
  return '"${text.substring(0, 57)}..."';
}

String? _blobCid(Object? blob) {
  if (blob is! Map) return null;
  final ref = blob['ref'];
  if (ref is! Map) return null;
  final link = ref[r'$link'];
  return link is String ? link : null;
}

List<String> _liveShotCids(Object? raw) {
  if (raw is! List) return const [];
  return [for (final item in raw) ?_blobCid(item)];
}

String _playersLabel(Object? raw) {
  if (raw is! Map) return 'unset';
  final min = raw['min'], max = raw['max'];
  if (min == null && max == null) return 'unset';
  return min == max ? '$min' : '$min-$max';
}

bool _listsEqual(List<Object?> a, List<Object?> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

String _playersRecordLabel(({int min, int max}) players) =>
    players.min == players.max ? '${players.min}' : '${players.min}-${players.max}';

bool _playersEqual(Object? live, ({int min, int max}) next) {
  if (live is! Map) return false;
  return live['min'] == next.min && live['max'] == next.max;
}

/// Returns the metadata and image fields in [liveValue] that publishing
/// [listing] (plus optional [capturedScreenshots]) will overwrite.
List<ListingChange> listingOverwrites(
  ReleaseListingManifest listing,
  Json liveValue, {
  List<HubImage> capturedScreenshots = const [],
}) {
  final changes = <ListingChange>[];

  if (listing.name != null && listing.name != liveValue['name']) {
    changes.add((
      field: 'name',
      summary: 'name: ${_quote(liveValue['name'])} -> ${_quote(listing.name)}',
    ));
  }
  if (listing.tagline != null &&
      listing.tagline != (liveValue['tagline'] ?? '')) {
    changes.add((
      field: 'tagline',
      summary:
          'tagline: ${_quote(liveValue['tagline'])} -> ${_quote(listing.tagline)}',
    ));
  }
  if (listing.description != null &&
      listing.description != (liveValue['description'] ?? '')) {
    changes.add((
      field: 'description',
      summary:
          'description: ${_quote(liveValue['description'])} -> ${_quote(listing.description)}',
    ));
  }
  if (listing.tags != null) {
    final liveTags = (liveValue['tags'] as List? ?? const []).cast<Object?>();
    if (!_listsEqual(liveTags, listing.tags!)) {
      changes.add((
        field: 'tags',
        summary: 'tags: [${liveTags.join(', ')}] -> [${listing.tags!.join(', ')}]',
      ));
    }
  }
  if (listing.players != null &&
      !_playersEqual(liveValue['players'], listing.players!)) {
    changes.add((
      field: 'players',
      summary:
          'players: ${_playersLabel(liveValue['players'])} -> ${_playersRecordLabel(listing.players!)}',
    ));
  }
  if (listing.version != null && listing.version != liveValue['version']) {
    changes.add((
      field: 'version',
      summary:
          'version: ${_quote(liveValue['version'])} -> ${_quote(listing.version)}',
    ));
  }
  if (listing.icon != null) {
    final liveIconCid = _blobCid(liveValue['icon']);
    final nextIconCid = fileCid(listing.icon!.bytes);
    if (liveIconCid != nextIconCid) {
      changes.add((
        field: 'icon',
        summary: liveIconCid == null
            ? 'cover image (icon): will be added'
            : 'cover image (icon): will overwrite existing cover',
      ));
    }
  }
  final nextShots =
      listing.screenshots ??
      (capturedScreenshots.isNotEmpty ? capturedScreenshots : null);
  if (nextShots != null) {
    final liveCids = _liveShotCids(liveValue['screenshots']);
    final nextCids = [for (final shot in nextShots) fileCid(shot.bytes)];
    if (!_listsEqual(liveCids, nextCids)) {
      changes.add((
        field: 'screenshots',
        summary: liveCids.isEmpty
            ? 'screenshots: will add ${nextCids.length} image(s)'
            : 'screenshots: will overwrite ${liveCids.length} live image(s) with ${nextCids.length} from build',
      ));
    }
  }
  return changes;
}
