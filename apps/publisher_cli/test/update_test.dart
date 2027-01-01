import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart' show Ed25519;
import 'package:devolve_publisher_cli/devolve_publisher_cli.dart' as cli;
import 'package:devolve_publisher_cli/src/commands/update.dart';
import 'package:devolve_publisher_cli/src/failure.dart';
import 'package:devolve_publisher_cli/src/updates/install.dart';
import 'package:devolve_publisher_cli/src/version.dart';
import 'package:devolve_publisher_cli/src/updates/trust.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  Matcher failure(String code) =>
      throwsA(isA<CliFailure>().having((e) => e.code, 'code', code));

  test('repository root authenticates its authorized release keys', () async {
    final policy = await ReleaseKeys.load(Directory('release'));
    expect(policy.keys, isNotEmpty);
    expect(policy.keys, isNot(contains(policy.root)));
  });

  test('source builds refuse to self-update before reading config', () async {
    final out = StringBuffer();
    expect(
      await cli.run([
        'update',
        '--config',
        'pubspec.yaml',
        '--json',
      ], output: out),
      1,
    );
    expect(jsonDecode(out.toString())['code'], 'update_disabled');
  });

  test(
    'signed checks authenticate exact manifest bytes with the pinned key',
    () async {
      final algorithm = Ed25519();
      final pair = await algorithm.newKeyPair();
      final root = await algorithm.newKeyPair();
      final key = base64Encode((await root.extractPublicKey()).bytes);
      final signer = base64Encode((await pair.extractPublicKey()).bytes);
      final state = await Directory.systemTemp.createTemp('update-state-');
      addTearDown(() => state.delete(recursive: true));
      final expires = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
      List<int> authorize(int version, List<String> keys, {int? until}) =>
          utf8.encode(
            jsonEncode({
              'type': 'devolve-cli-release-keys',
              'format': 1,
              'version': version,
              'expires': until ?? expires,
              'keys': keys,
            }),
          );
      var policy = authorize(1, [signer]);
      var corrupt = false;
      final origin = Uri.https('publisher.example.org');
      final bytes = utf8.encode(
        jsonEncode({
          cliTarget: {
            'format': 1,
            'file': 'devolve-$cliTarget.zip',
            'version': '42.0.0',
            'updateKey': key,
            'revision': 'b' * 40,
            'sha256': 'a' * 64,
          },
        }),
      );
      final signature = (await algorithm.sign(bytes, keyPair: pair)).bytes;
      Future<Map> check({
        List<int>? body,
        List<int>? sig,
        int status = 200,
        String? pin,
      }) => checkUpdate(
        MockClient((request) async {
          expect(request.url.origin, origin.origin);
          expect(request.followRedirects, false);
          expect(request.headers.containsKey('authorization'), false);
          if (request.url.path == '/agents/publish/release-keys.json') {
            return http.Response.bytes(corrupt ? [...policy, 10] : policy, 200);
          }
          if (request.url.path == '/agents/publish/release-keys.json.sig') {
            return http.Response.bytes(
              (await algorithm.sign(policy, keyPair: root)).bytes,
              200,
            );
          }
          if (request.url.path == '/agents/publish/downloads.json') {
            return http.Response.bytes(body ?? bytes, 200);
          }
          expect(request.url.path, '/agents/publish/downloads.json.sig');
          return http.Response.bytes(sig ?? signature, status);
        }),
        origin,
        key: pin ?? key,
        stateDirectory: state,
      );
      corrupt = true;
      await expectLater(check(), failure('update_signature'));
      corrupt = false;
      expect((await check())['verified'], true);
      await expectLater(
        check(body: [...bytes, 10]),
        failure('update_signature'),
      );
      await expectLater(
        check(sig: signature.sublist(1)),
        failure('update_signature'),
      );
      await expectLater(check(status: 302), failure('update_signature'));
      final other = await algorithm.newKeyPair();
      await expectLater(
        check(pin: base64Encode((await other.extractPublicKey()).bytes)),
        failure('update_signature'),
      );
      // Rotate without changing the installed root. A stale manifest cannot
      // prevent a client from remembering a newly signed revocation.
      final next = base64Encode((await other.extractPublicKey()).bytes);
      final nextSig = (await algorithm.sign(bytes, keyPair: other)).bytes;
      await expectLater(check(sig: nextSig), failure('update_signature'));
      policy = authorize(2, [signer, next]);
      expect((await check(sig: nextSig))['keyVersion'], 2);
      expect((await check())['keyVersion'], 2);
      policy = authorize(3, [next]);
      await expectLater(check(), failure('update_signature'));
      policy = authorize(1, [signer]);
      await expectLater(check(), failure('update_rollback'));
      policy = authorize(3, [signer]);
      await expectLater(check(), failure('update_rollback'));
      policy = authorize(4, [next], until: 1);
      await expectLater(check(sig: nextSig), failure('update_expired'));
      policy = authorize(3, [next]);
      expect((await check(sig: nextSig))['keyVersion'], 3);
      policy = authorize(4, [key]);
      await expectLater(check(), throwsFormatException);
      policy = authorize(4, []);
      await expectLater(check(sig: nextSig), failure('update_signature'));
    },
  );

  test(
    'checksum, target, release revision and key must agree before extraction',
    () {
      final metadata = {
        'format': 1,
        'version': '1.0.0',
        'target': cliTarget,
        'revision': 'a' * 40,
        'updateKey': 'key',
      };
      final archive = Archive()
        ..addFile(ArchiveFile.string('release.json', jsonEncode(metadata)))
        ..addFile(ArchiveFile.string(binaryName, 'executable'));
      final bytes = ZipEncoder().encodeBytes(archive);
      final release = {
        'verified': true,
        'sha256': sha256.convert(bytes).toString(),
        'latest': '1.0.0',
        'revision': 'a' * 40,
      };
      expect(utf8.decode(releaseBinary(bytes, release, 'key')), 'executable');
      expect(
        () => releaseBinary([...bytes, 0], release, 'key'),
        failure('update_integrity'),
      );
      expect(
        () => releaseBinary(bytes, release, 'other'),
        failure('update_integrity'),
      );
      for (final change in [
        {'verified': false},
        {'latest': '2.0.0'},
        {'revision': 'b' * 40},
      ]) {
        expect(
          () => releaseBinary(bytes, {...release, ...change}, 'key'),
          failure('update_integrity'),
        );
      }
      archive.addFile(
        ArchiveFile.string(
          'release.json',
          jsonEncode({...metadata, 'target': 'wrong'}),
        ),
      );
      final wrong = ZipEncoder().encodeBytes(archive);
      expect(
        () => releaseBinary(wrong, {
          ...release,
          'sha256': sha256.convert(wrong).toString(),
        }, 'key'),
        failure('update_integrity'),
      );
    },
  );

  test(
    'post-install failure restores the working executable',
    () async {
      final root = await Directory.systemTemp.createTemp('devolve rollback ');
      addTearDown(() => root.delete(recursive: true));
      final installed = File.fromUri(root.uri.resolve('devolve'));
      final original = "#!/bin/sh\necho '${jsonEncode(versionInfo)}'\n";
      await installed.writeAsString(original);
      await Process.run('/bin/chmod', ['755', installed.path]);
      final stage = await root.createTemp('stage-');
      final next = File.fromUri(stage.uri.resolve('devolve'));
      await next.writeAsString('failed');
      var observed = false;
      await expectLater(
        replaceUnix(installed, next, (file) async {
          observed = (await file.readAsString()) == 'failed';
          throw StateError('forced failure');
        }, preserveBackup: () => fail('rollback failed')),
        failure('update_rollback'),
      );
      expect(observed, true);
      expect(await installed.readAsString(), original);
      expect((await Process.run(installed.path, [])).exitCode, 0);
    },
    skip: Platform.isWindows,
  );
}
