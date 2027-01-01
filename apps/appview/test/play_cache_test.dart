import 'package:devolve_node/devolve_node.dart';
import 'package:devolve_node/src/hub/play_cache.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:devolve_node/src/policy_store.dart' show initializePolicy;
import 'package:test/test.dart';

void main() {
  test(
    'purge outbox follows committed rendering changes on both databases',
    () async {
      final store = AppViewStore.open(
        ':memory:',
        policyPath: ':memory:',
        directoryPath: ':memory:',
      );
      addTearDown(store.close);
      final directory = GameDirectory(store.directoryDb);
      final deliveries = <String>[];
      Future<void> send(List<String> tags) async => deliveries.addAll(tags);
      final queue = PlayCacheInvalidator(directory.db, store.policyDb, send);
      const did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
      const key = '3kzaaaaaaaaaa';
      const uri = 'at://$did/$catalogCollection/$key';
      const handle = 'dev.example';
      final tags = queue.tagsFor(
        handle: handle,
        did: did,
        game: uri,
        slug: 'a',
      );
      final bTags = queue.tagsFor(
        handle: handle,
        did: did,
        game: uri,
        slug: 'b',
      );
      final row = {
        r'$type': catalogCollection,
        'name': 'A',
        'tagline': 'First',
        'playUrl': 'https://games.example/play',
        'updatedAt': '2026-12-03T09:00:00.000Z',
      };
      Future<void> edit(int seq, String action, Map<String, dynamic>? value) =>
          directory.onCommit(
            FirehoseCommit(
              seq: seq,
              repo: did,
              time: DateTime.utc(2026),
              ops: [
                FirehoseOp(
                  action: action,
                  path: '$catalogCollection/$key',
                  cid: 'cid$seq',
                  record: value,
                ),
              ],
            ),
          );
      Future<void> expectTags(Set<String> expected) async {
        deliveries.clear();
        await queue.drain();
        expect(deliveries.toSet(), expected);
      }

      await edit(1, 'create', row);
      await expectTags({tags[2]});
      await edit(2, 'update', {...row, 'version': 'new-build'});
      await expectTags({});
      await edit(3, 'update', {...row, 'tagline': 'New'});
      await expectTags({tags[2]});
      final renamed = {...row, 'name': 'B'};
      await edit(4, 'update', renamed);
      await expectTags({tags[2], bTags[2]});
      directory.db.execute('BEGIN');
      await edit(5, 'update', row);
      directory.db.execute('ROLLBACK');
      await expectTags({});
      queue.identityChanged(did, 'new.example');
      await expectTags({tags[0]});
      queue.identityChanged('did:plc:other', handle);
      await expectTags({tags[3]});
      store.setModerationBlock(kind: 'game', target: uri);
      await expectTags({tags[1]});
      store.removeModerationBlock(kind: 'game', target: uri);
      await expectTags({tags[1]});
      store.setModerationBlock(kind: 'did', target: did);
      await expectTags({tags[0]});
      await edit(6, 'delete', null);
      await expectTags({bTags[2]});
    },
  );

  test(
    'a failed delivery survives restart and an edit during delivery is retried',
    () async {
      final db = sqlite3.openInMemory();
      addTearDown(db.dispose);
      GameDirectory(db);
      initializePolicy(db);
      PlayCacheInvalidator queue(Future<void> Function(List<String>) send) =>
          PlayCacheInvalidator(db, db, send);
      final offline = queue((_) async => throw StateError('offline'));
      offline.tagsFor(
        handle: 'x.example',
        did: 'did:plc:x',
        game: 'at://x',
        slug: 'x',
      );
      offline.identityChanged('did:plc:x', null);
      await expectLater(offline.drain(), throwsStateError);
      var attempts = 0;
      final restarted = queue((batch) async {
        expect(batch, hasLength(1));
        if (++attempts == 1) offline.identityChanged('did:plc:x', null);
      });
      await restarted.drain();
      await restarted.drain();
      await restarted.drain();
      expect(attempts, 2);
    },
  );
}
