import 'package:devolve_publisher_cli/src/listing_diff.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:test/test.dart';

void main() {
  final coverA = HubImage([1, 2, 3, 4], mimeType: 'image/png');
  final coverB = HubImage([9, 8, 7, 6], mimeType: 'image/png');
  final shot1 = HubImage([10, 11], mimeType: 'image/png');
  final shot2 = HubImage([20, 21], mimeType: 'image/png');

  Json liveRecord() => {
    'name': 'NeoBike Arena',
    'tagline': 'Dashboard tagline',
    'description': 'Dashboard description',
    'tags': ['arcade', '3d'],
    'players': {'min': 1, 'max': 4},
    'version': '1.0.0',
    'icon': coverA.descriptor(fileCid(coverA.bytes)),
    'screenshots': [shot1.descriptor(fileCid(shot1.bytes))],
  };

  test('returns empty list when all declared fields match live listing', () {
    final manifest = ReleaseListingManifest(
      name: 'NeoBike Arena',
      tagline: 'Dashboard tagline',
      description: 'Dashboard description',
      tags: ['arcade', '3d'],
      players: (min: 1, max: 4),
      version: '1.0.0',
      icon: coverA,
      screenshots: [shot1],
    );
    expect(listingOverwrites(manifest, liveRecord()), isEmpty);
  });

  test('omitted fields in devolve.json are not flagged as overwrites', () {
    final manifest = ReleaseListingManifest(
      name: 'NeoBike Arena',
      version: '1.0.0',
    );
    expect(listingOverwrites(manifest, liveRecord()), isEmpty);
  });

  test('flags changed cover image, screenshots, and metadata fields', () {
    final manifest = ReleaseListingManifest(
      name: 'NeoBike Arena',
      tagline: 'CLI tagline',
      tags: ['arcade', 'neon'],
      version: '1.1.0',
      icon: coverB,
      screenshots: [shot2, shot1],
    );
    final changes = listingOverwrites(manifest, liveRecord());
    expect(
      changes.map((c) => c.field).toList(),
      ['tagline', 'tags', 'version', 'icon', 'screenshots'],
    );
    expect(
      changes.firstWhere((c) => c.field == 'icon').summary,
      contains('overwrite existing cover'),
    );
    expect(
      changes.firstWhere((c) => c.field == 'screenshots').summary,
      contains('overwrite 1 live image(s) with 2'),
    );
  });
}
