import 'dart:convert';
import 'dart:io';

import 'package:devolve_node/devolve_node.dart';
import 'package:devolve_node/src/policy_store.dart';
import 'package:devolve_node/src/split_store.dart';
import 'package:test/test.dart';

void main() {
  test(
    'split-store preserves bindings, publisher links, policy and cursor across cutover',
    () {
      final temp = Directory.systemTemp.createTempSync('devolve-split-');
      addTearDown(() => temp.deleteSync(recursive: true));
      final source = '${temp.path}/rooms.db';
      final target = '${temp.path}/new';
      final env = {
        'DEVOLVE_CREDENTIALS_KEY': base64Encode(List.filled(32, 1)),
        'AUTHORITY_CREDENTIALS_KEY': base64Encode(List.filled(32, 2)),
      };
      final old = CredentialCipher.fromEnvironment(environment: env);
      final next = CredentialCipher.fromEnvironment(
        environment: {
          'DEVOLVE_CREDENTIALS_KEY': env['AUTHORITY_CREDENTIALS_KEY']!,
        },
      );
      final legacy = AppViewStore.open(source);
      final date = DateTime.utc(2025);
      final scope = 'g/did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/3k2a222222222';
      const did = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
      const publisher = 'did:plc:cccccccccccccccccccccccc';
      legacy.db.execute(
        'CREATE TABLE game_authorities (scope TEXT PRIMARY KEY, did TEXT UNIQUE, created_at TEXT)',
      );
      legacy.db.execute('INSERT INTO game_authorities VALUES (?, ?, ?)', [
        scope,
        did,
        date.toIso8601String(),
      ]);
      for (final id in [did, publisher]) {
        legacy.upsertGuestCredential(
          StoredGuestCredential(
            did: id,
            handle: '$id.test',
            password: old.encrypt(id, 'password', purpose: 'password'),
            refreshToken: old.encrypt(id, 'refresh', purpose: 'refresh_token'),
            createdAt: date,
          ),
        );
      }
      legacy.db.execute(
        "INSERT INTO identity_links(bluesky_did,guest_did,verified_via,created_at) VALUES ('did:plc:owner',?,'hosted_publisher',?)",
        [publisher, date.toIso8601String()],
      );
      GameDirectory(legacy.db);
      legacy.db.execute('INSERT INTO hub_firehose VALUES (?, ?, ?)', [
        'feed',
        123,
        456,
      ]);
      legacy.setModerationBlock(kind: 'did', target: publisher);
      legacy.approveDidWeb('did:web:studio.example');
      legacy.close();

      expect(
        () => splitStore(source, target, {
          ...env,
          'DEVOLVE_CREDENTIALS_KEY': env['AUTHORITY_CREDENTIALS_KEY']!,
        }),
        throwsA(isA<CredentialCipherException>()),
      );
      expect(Directory(target).existsSync(), isFalse);
      splitStore(source, target, env);
      expect(() => splitStore(source, target, env), throwsFormatException);
      final app = AppViewStore.open(
        '$target/appview/identity.db',
        directoryPath: '$target/appview/directory.db',
        policyPath: '$target/policy/policy.db',
      );
      addTearDown(app.close);
      expect(app.guestCredentialFor(did), isNull);
      expect(
        old.decrypt(
          publisher,
          app.guestCredentialFor(publisher)!.password,
          purpose: 'password',
        ),
        'password',
      );
      expect(
        app.db
            .select('SELECT guest_did FROM identity_links')
            .single['guest_did'],
        publisher,
      );
      expect(
        app.directoryDb
            .select('SELECT cursor FROM hub_firehose')
            .single['cursor'],
        123,
      );
      final vault = AuthorityStore.open('$target/authority/authority.db');
      addTearDown(vault.close);
      expect(vault.authorityDidForScope(scope), did);
      expect(vault.guestCredentialFor(publisher), isNull);
      final cred = vault.guestCredentialFor(did)!;
      expect(
        next.decrypt(did, cred.refreshToken, purpose: 'refresh_token'),
        'refresh',
      );
      expect(next.decrypt(did, cred.password, purpose: 'password'), 'password');
      expect(
        () => old.decrypt(did, cred.password, purpose: 'password'),
        throwsA(isA<CredentialCipherException>()),
      );
      final policy = PolicyReader.open('$target/policy/policy.db');
      addTearDown(policy.close);
      expect(policy.isDidWebApproved('did:web:studio.example'), isTrue);
      expect(policy.isDidBlocked(publisher), isTrue);
      final revision = policy.moderationRevision();
      app.removeModerationBlock(kind: 'did', target: publisher);
      expect(policy.moderationRevision(), greaterThan(revision));
      expect(policy.isDidBlocked(publisher), isFalse);
      for (final db in [app.policyDb, app.directoryDb]) {
        expect(
          db.select(
            "SELECT name FROM sqlite_master WHERE name IN ('guest_credentials','game_authorities','identity_links')",
          ),
          isEmpty,
        );
      }
      expect(
        app.db.select(
          "SELECT name FROM sqlite_master WHERE name IN ('hub_firehose','game_authorities','approved_did_web')",
        ),
        isEmpty,
      );
      final original = AppViewStore.open(source);
      addTearDown(original.close);
      expect(
        original.db.select('SELECT did FROM game_authorities').single['did'],
        did,
      );
      expect(
        old.decrypt(
          did,
          original.guestCredentialFor(did)!.password,
          purpose: 'password',
        ),
        'password',
      );
    },
  );
}
