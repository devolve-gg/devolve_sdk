import 'dart:io';
import 'package:devolve_node/devolve_node.dart';
import 'package:test/test.dart';

void main() {
  test('publisher permissions and revocation survive a second connection', () {
    final dir = Directory.systemTemp.createTempSync();
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/identity.db';
    final store = AppViewStore.open(path);
    const did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
    final token = store.issuePublisher(
      did,
      permissions: {'analytics'},
    )['session'];
    final other = store.issuePublisher(did)['session'];
    final replica = AppViewStore.open(path);
    addTearDown(replica.close);
    expect(replica.publisherFor('Bearer $token', 'analytics'), did);
    expect(replica.publisherFor('Bearer $token', 'storage'), isNull);
    store.revokePublisher('Bearer $token');
    store.close();
    expect(replica.publisherFor('Bearer $token', 'analytics'), isNull);
    expect(replica.publisherFor('Bearer $other', 'storage'), did);
    replica.db.execute('UPDATE publisher_sessions SET expires=0');
    expect(replica.publisherFor('Bearer $other', 'storage'), isNull);
  });

  test('audit event uses server actor and failed insert rolls back the edit', () {
    final store = AppViewStore.open(':memory:');
    addTearDown(store.close);
    store.operatorChange(
      'operator',
      'did.block',
      'user',
      () => store.setModerationBlock(
        kind: 'did',
        target: 'user',
        note: 'spoofed actor',
      ),
    );
    final row = store.policyDb.select('SELECT * FROM operator_events').single;
    expect(row['actor'], 'operator');
    expect(row['previous'], 'null');
    expect(row['current'], '{"blocked":1}');
    expect(
      () => store.policyDb.execute('DELETE FROM operator_events'),
      throwsA(anything),
    );
    store.policyDb.execute(
      "CREATE TRIGGER reject BEFORE INSERT ON operator_events BEGIN SELECT RAISE(ABORT,'denied'); END;",
    );
    expect(
      () => store.operatorChange(
        'operator',
        'did.restore',
        'user',
        () => store.removeModerationBlock(kind: 'did', target: 'user'),
      ),
      throwsA(anything),
    );
    expect(store.isDidBlocked('user'), isTrue);
  });
}
