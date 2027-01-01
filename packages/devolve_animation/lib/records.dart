// AGPL-3.0-only with the client SDK additional permission in the repository LICENSE.

/// Optional storage bridge to the player's public AT Protocol repository.
library;

import 'package:devolve_core/devolve_core.dart' show PublicPlayerRecords;

import 'devolve_animation.dart';

export 'devolve_animation.dart';

/// Use a game-owned collection whose record contains only an animation string.
/// Keep legacy records in their original collection.
final class PublicAnimationStore implements AnimationStore {
  const PublicAnimationStore(this.records);
  final PublicPlayerRecords records;

  @override
  Future<StoredAnimation?> load(String key) async {
    final row = await records.load(key);
    if (row == null) return null;
    final source = row.value['animation'];
    if (row.value.length != 2 || source is! String) {
      throw const FormatException('Unexpected animation record');
    }
    return (revision: row.cid, source: source);
  }

  @override
  Future<String> save(String key, String source, String? expectedRevision) =>
      records.save(
        key,
        {'animation': source},
        expectedCid: expectedRevision,
        createOnly: expectedRevision == null,
      );
}
