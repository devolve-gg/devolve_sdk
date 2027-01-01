import 'dart:io';

import 'package:devolve_node/devolve_node.dart';
import 'package:test/test.dart';

void main() {
  test('revocations survive restart and expire independently', () async {
    final dir = await Directory.systemTemp.createTemp('appview-sessions');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}/identity.db';
    final now = DateTime.utc(2027);
    final first = AppViewStore.open(path);
    first.revokePlayerSession(
      'session1',
      now.millisecondsSinceEpoch + 1000,
      now,
    );
    first.close();
    final reopened = AppViewStore.open(path);
    addTearDown(reopened.close);
    expect(reopened.playerSessionRevoked('session1'), isTrue);
    expect(reopened.playerSessionRevoked('session2'), isFalse);
    reopened.revokePlayerSession(
      'session2',
      now.millisecondsSinceEpoch + 3000,
      now.add(const Duration(seconds: 2)),
    );
    expect(reopened.playerSessionRevoked('session1'), isFalse);
    expect(reopened.playerSessionRevoked('session2'), isTrue);
  });
}
