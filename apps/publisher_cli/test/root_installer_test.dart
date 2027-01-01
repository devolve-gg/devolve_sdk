@TestOn('!windows')
library;

import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart' show Ed25519, SimpleKeyPair;
import 'package:devolve_publisher_cli/src/version.dart';
import 'package:test/test.dart';

File _repoFile(String relativePath) {
  final direct = File(relativePath);
  if (direct.existsSync()) return direct;
  return File('../../$relativePath');
}

List<int> _buildFakeReleaseZip(String target, String version) {
  final script = utf8.encode(
    '#!/bin/sh\n'
    'if [ "\${1:-}" = "--version" ]; then\n'
    '  printf \'%s\\n\' \'devolve $version ($target, unknown)\'\n'
    '  exit 0\n'
    'fi\n'
    'exit 1\n',
  );
  final file = ArchiveFile('devolve', script.length, script)..mode = 0x81ed;
  final archive = Archive()..addFile(file);
  return ZipEncoder().encodeBytes(archive, modified: DateTime.utc(2020));
}

Future<void> _writeReleaseDir({
  required Directory dir,
  required SimpleKeyPair rootKeyPair,
  required SimpleKeyPair releaseKeyPair,
  required String target,
  required String version,
  required int expires,
  bool includeRootInKeys = false,
}) async {
  final algorithm = Ed25519();
  final rootPub = base64Encode((await rootKeyPair.extractPublicKey()).bytes);
  final releasePub = base64Encode(
    (await releaseKeyPair.extractPublicKey()).bytes,
  );

  final zipName = 'devolve-$target.zip';
  final zipBytes = _buildFakeReleaseZip(target, version);
  await File.fromUri(dir.uri.resolve(zipName)).writeAsBytes(zipBytes);

  final releaseKeysBytes = utf8.encode(
    jsonEncode({
      'type': 'devolve-cli-release-keys',
      'format': 1,
      'version': 1,
      'expires': expires,
      'keys': includeRootInKeys ? [rootPub] : [releasePub],
    }),
  );
  final releaseKeysSig = (await algorithm.sign(
    releaseKeysBytes,
    keyPair: rootKeyPair,
  )).bytes;
  await File.fromUri(
    dir.uri.resolve('release-keys.json'),
  ).writeAsBytes(releaseKeysBytes);
  await File.fromUri(
    dir.uri.resolve('release-keys.json.sig'),
  ).writeAsBytes(releaseKeysSig);

  final manifestBytes = utf8.encode(
    '${const JsonEncoder.withIndent('  ').convert({
      target: {
        'format': 1,
        'version': version,
        'revision': 'unknown',
        'updateKey': rootPub,
        'file': zipName,
        'sha256': sha256.convert(zipBytes).toString(),
      },
    })}\n',
  );
  final manifestSig = (await algorithm.sign(
    manifestBytes,
    keyPair: releaseKeyPair,
  )).bytes;
  await File.fromUri(
    dir.uri.resolve('downloads.json'),
  ).writeAsBytes(manifestBytes);
  await File.fromUri(
    dir.uri.resolve('downloads.json.sig'),
  ).writeAsBytes(manifestSig);
}

Future<ProcessResult> _runInstaller(
  File installer,
  List<String> args,
) => Process.run('/bin/sh', [installer.absolute.path, ...args]);

void main() {
  final installer = _repoFile('install.sh');

  test('embedded root public key matches release/root.pub', () async {
    final rootPub = (await _repoFile(
      'apps/publisher_cli/release/root.pub',
    ).readAsString()).trim();
    final script = await installer.readAsString();
    expect(script, contains("ROOT_PUBKEY='$rootPub'"));
  });

  test('PowerShell verifies delegation and manifest signatures before opening an archive', () async {
    final temp = await Directory.systemTemp.createTemp('windows-root-installer-');
    addTearDown(() => temp.delete(recursive: true));
    final algorithm = Ed25519();
    final root = await algorithm.newKeyPair();
    final release = await algorithm.newKeyPair();
    final rootPub = base64Encode((await root.extractPublicKey()).bytes);
    final advertisedRoot = (await _repoFile('apps/publisher_cli/release/root.pub').readAsString()).trim();
    final original = await _repoFile('install.ps1').readAsString();
    expect(original, contains("\$RootPubKey = '$advertisedRoot'"));
    final script = await File('${temp.path}/install.ps1').writeAsString(
      original.replaceFirst(advertisedRoot, rootPub),
    );
    final source = await Directory('${temp.path}/release').create();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    Future<void> write(int expires) => _writeReleaseDir(
      dir: source, rootKeyPair: root, releaseKeyPair: release,
      target: 'windows-amd64', version: '0.1.0', expires: expires,
    );
    Future<String> install() async {
      final result = await Process.run(
        'pwsh', ['-NoProfile', '-NonInteractive', '-File', script.path],
        environment: {
          'PROCESSOR_ARCHITECTURE': 'AMD64',
          'PROCESSOR_ARCHITEW6432': '',
          'DEVOLVE_INSTALL_SOURCE': source.path,
          'DEVOLVE_INSTALL_SHA256': '',
          'DEVOLVE_BIN_DIR': '${temp.path}/bin',
        },
      );
      expect(result.exitCode, isNot(0));
      expect(await File('${temp.path}/bin/devolve.exe').exists(), isFalse);
      return result.stderr as String;
    }
    await write(now + 3600);
    // The fixture archive has no Windows executable. Going as far as the
    // archive check demonstrates both signatures and the digest verified.
    expect(await install(), contains('Missing devolve.exe'));

    final zip = File('${source.path}/devolve-windows-amd64.zip');
    await zip.writeAsString('modified archive');
    expect(await install(), contains('Checksum mismatch'));
    await write(now + 3600);

    final manifest = File('${source.path}/downloads.json');
    await manifest.writeAsString(' ', mode: FileMode.append);
    expect(await install(), contains('Downloads manifest signature failed'));

    await write(now - 1);
    expect(await install(), contains('Invalid or expired release key authorization'));

    final signature = File('${source.path}/release-keys.json.sig');
    await signature.writeAsBytes(List.filled(64, 0));
    expect(await install(), contains('Release key authorization signature failed'));
  }, skip: !Platform.environment['PATH']!.split(':').any(
    (path) => File('$path/pwsh').existsSync(),
  ));

  test('macOS uses Homebrew OpenSSL 3 when PATH has OpenSSL 1.1', () async {
    final temp = await Directory.systemTemp.createTemp('installer-openssl-');
    addTearDown(() => temp.delete(recursive: true));
    final old = File('${temp.path}/openssl');
    await old.writeAsString('''#!/bin/sh
if [ "\$1" = version ]; then echo "OpenSSL 1.1.1w"; exit 0; fi
exit 1
''');
    await Process.run('chmod', ['700', old.path]);
    final root = await Ed25519().newKeyPair();
    final rootPub = base64Encode((await root.extractPublicKey()).bytes);
    await _writeReleaseDir(
      dir: temp,
      rootKeyPair: root,
      releaseKeyPair: await Ed25519().newKeyPair(),
      target: cliTarget,
      version: '0.1.0',
      expires: DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
    );
    final result = await Process.run(
      '/bin/sh',
      [installer.absolute.path, '--source', temp.path, '--root-key', rootPub],
      environment: {
        'PATH': '${temp.path}:${Platform.environment['PATH']}',
        'DEVOLVE_BIN_DIR': '${temp.path}/bin',
      },
    );
    expect(result.exitCode, 0, reason: result.stderr.toString());
  }, skip: !Platform.isMacOS || ![
    '/opt/homebrew/opt/openssl@3/bin/openssl',
    '/usr/local/opt/openssl@3/bin/openssl',
  ].any((path) => File(path).existsSync()));

  test('installs, upgrades, and rejects tampered or expired releases', () async {
    final algorithm = Ed25519();
    final rootPair = await algorithm.newKeyPair();
    final releasePair = await algorithm.newKeyPair();
    final rootPub = base64Encode((await rootPair.extractPublicKey()).bytes);
    final futureExpiry = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;

    final tempRoot = await Directory.systemTemp.createTemp('root-installer-');
    addTearDown(() => tempRoot.delete(recursive: true));

    final sourceDir = await Directory(
      '${tempRoot.path}/source',
    ).create(recursive: true);
    final binDir = await Directory(
      '${tempRoot.path}/bin',
    ).create(recursive: true);
    final freshBinDir = Directory('${tempRoot.path}/fresh-bin');

    // 1. Fresh install (0.1.0).
    await _writeReleaseDir(
      dir: sourceDir,
      rootKeyPair: rootPair,
      releaseKeyPair: releasePair,
      target: cliTarget,
      version: '0.1.0',
      expires: futureExpiry,
    );
    final installResult = await _runInstaller(installer, [
      '--source',
      sourceDir.path,
      '--dir',
      binDir.path,
      '--root-key',
      rootPub,
    ]);
    expect(
      installResult.exitCode,
      0,
      reason: 'stdout=${installResult.stdout}\nstderr=${installResult.stderr}',
    );
    final installed = File('${binDir.path}/devolve');
    expect(await installed.exists(), isTrue);
    final v1 = await Process.run(installed.path, ['--version']);
    expect(v1.exitCode, 0);
    expect(v1.stdout.toString().trim(), 'devolve 0.1.0 ($cliTarget, unknown)');

    // 2. Clean upgrade (0.2.0) over the existing binary.
    await _writeReleaseDir(
      dir: sourceDir,
      rootKeyPair: rootPair,
      releaseKeyPair: releasePair,
      target: cliTarget,
      version: '0.2.0',
      expires: futureExpiry,
    );
    final upgradeResult = await _runInstaller(installer, [
      '--source',
      sourceDir.path,
      '--dir',
      binDir.path,
      '--root-key',
      rootPub,
    ]);
    expect(
      upgradeResult.exitCode,
      0,
      reason: 'stdout=${upgradeResult.stdout}\nstderr=${upgradeResult.stderr}',
    );
    final v2 = await Process.run(installed.path, ['--version']);
    expect(v2.exitCode, 0);
    expect(v2.stdout.toString().trim(), 'devolve 0.2.0 ($cliTarget, unknown)');
    expect(
      binDir.listSync().where(
        (e) => e.uri.pathSegments.last.startsWith('.devolve-install-'),
      ),
      isEmpty,
    );

    // 3. Tampered downloads.json (bad signature) must fail without corrupting.
    final manifestFile = File('${sourceDir.path}/downloads.json');
    final originalManifest = await manifestFile.readAsBytes();
    await manifestFile.writeAsBytes([...originalManifest, 10]);

    for (final targetDir in [binDir, freshBinDir]) {
      final res = await _runInstaller(installer, [
        '--source',
        sourceDir.path,
        '--dir',
        targetDir.path,
        '--root-key',
        rootPub,
      ]);
      expect(res.exitCode, isNonZero);
    }
    expect(await File('${freshBinDir.path}/devolve').exists(), isFalse);
    final afterTamperManifest = await Process.run(installed.path, [
      '--version',
    ]);
    expect(
      afterTamperManifest.stdout.toString().trim(),
      'devolve 0.2.0 ($cliTarget, unknown)',
    );

    // 4. Expired release-keys.json (validly signed by root) must fail.
    await _writeReleaseDir(
      dir: sourceDir,
      rootKeyPair: rootPair,
      releaseKeyPair: releasePair,
      target: cliTarget,
      version: '0.3.0',
      expires: DateTime.now().millisecondsSinceEpoch ~/ 1000 - 60,
    );
    for (final targetDir in [binDir, freshBinDir]) {
      final res = await _runInstaller(installer, [
        '--source',
        sourceDir.path,
        '--dir',
        targetDir.path,
        '--root-key',
        rootPub,
      ]);
      expect(res.exitCode, isNonZero);
    }
    expect(await File('${freshBinDir.path}/devolve').exists(), isFalse);
    final afterExpired = await Process.run(installed.path, ['--version']);
    expect(
      afterExpired.stdout.toString().trim(),
      'devolve 0.2.0 ($cliTarget, unknown)',
    );

    // 5. Tampered .zip bytes (checksum mismatch) must fail.
    await _writeReleaseDir(
      dir: sourceDir,
      rootKeyPair: rootPair,
      releaseKeyPair: releasePair,
      target: cliTarget,
      version: '0.3.0',
      expires: futureExpiry,
    );
    final zipFile = File('${sourceDir.path}/devolve-$cliTarget.zip');
    final zipBytes = await zipFile.readAsBytes();
    zipBytes[zipBytes.length - 1] ^= 0xff;
    await zipFile.writeAsBytes(zipBytes);

    for (final targetDir in [binDir, freshBinDir]) {
      final res = await _runInstaller(installer, [
        '--source',
        sourceDir.path,
        '--dir',
        targetDir.path,
        '--root-key',
        rootPub,
      ]);
      expect(res.exitCode, isNonZero);
    }
    expect(await File('${freshBinDir.path}/devolve').exists(), isFalse);
    final afterTamperZip = await Process.run(installed.path, ['--version']);
    expect(
      afterTamperZip.stdout.toString().trim(),
      'devolve 0.2.0 ($cliTarget, unknown)',
    );

    // 6. Root key listed in release-keys.json must be rejected.
    await _writeReleaseDir(
      dir: sourceDir,
      rootKeyPair: rootPair,
      releaseKeyPair: releasePair,
      target: cliTarget,
      version: '0.3.0',
      expires: futureExpiry,
      includeRootInKeys: true,
    );
    final rootInKeysRes = await _runInstaller(installer, [
      '--source',
      sourceDir.path,
      '--dir',
      freshBinDir.path,
      '--root-key',
      rootPub,
    ]);
    expect(rootInKeysRes.exitCode, isNonZero);
    expect(await File('${freshBinDir.path}/devolve').exists(), isFalse);

    // 7. --sha256 matches and mismatches as expected.
    await _writeReleaseDir(
      dir: sourceDir,
      rootKeyPair: rootPair,
      releaseKeyPair: releasePair,
      target: cliTarget,
      version: '0.3.0',
      expires: futureExpiry,
    );
    final zipHash = sha256
        .convert(await File('${sourceDir.path}/devolve-$cliTarget.zip').readAsBytes())
        .toString();
    final badShaRes = await _runInstaller(installer, [
      '--source',
      sourceDir.path,
      '--dir',
      freshBinDir.path,
      '--root-key',
      rootPub,
      '--sha256',
      '0' * 64,
    ]);
    expect(badShaRes.exitCode, isNonZero);
    expect(await File('${freshBinDir.path}/devolve').exists(), isFalse);

    final goodShaRes = await _runInstaller(installer, [
      '--source',
      sourceDir.path,
      '--dir',
      freshBinDir.path,
      '--root-key',
      rootPub,
      '--sha256',
      zipHash,
    ]);
    expect(
      goodShaRes.exitCode,
      0,
      reason: 'stdout=${goodShaRes.stdout}\nstderr=${goodShaRes.stderr}',
    );
    expect(await File('${freshBinDir.path}/devolve').exists(), isTrue);
    await File('${freshBinDir.path}/devolve').delete();

    // 8. --insecure-checksum-only works when signature files are absent.
    await File('${sourceDir.path}/release-keys.json').delete();
    await File('${sourceDir.path}/release-keys.json.sig').delete();
    await File('${sourceDir.path}/downloads.json.sig').delete();
    final insecureRes = await _runInstaller(installer, [
      '--source',
      sourceDir.path,
      '--dir',
      freshBinDir.path,
      '--insecure-checksum-only',
    ]);
    expect(
      insecureRes.exitCode,
      0,
      reason: 'stdout=${insecureRes.stdout}\nstderr=${insecureRes.stderr}',
    );
    final v3 = await Process.run('${freshBinDir.path}/devolve', ['--version']);
    expect(v3.stdout.toString().trim(), 'devolve 0.3.0 ($cliTarget, unknown)');
  });
}
