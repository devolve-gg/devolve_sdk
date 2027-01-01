import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';

import '../lib/src/version.dart';
import '../lib/src/updates/trust.dart';

/// CI smoke test for a native ZIP compiled in this job.
Future<void> main(List<String> args) async {
  final directory = Directory(args.single);
  final manifest = jsonDecode(
    await File.fromUri(directory.uri.resolve('downloads.json')).readAsString(),
  );
  final name = 'devolve-$cliTarget.zip';
  final entry = manifest[cliTarget];
  final bytes = await File.fromUri(directory.uri.resolve(name)).readAsBytes();
  if (entry['file'] != name ||
      entry['version'] != cliVersion ||
      entry['sha256'] != sha256.convert(bytes).toString()) {
    throw StateError('Invalid download manifest for $name.');
  }
  final trust = Platform.environment['DEVOLVE_UPDATE_TRUST_DIR'];
  final policy = trust == null
      ? null
      : await ReleaseKeys.load(Directory(trust));
  final archive = ZipDecoder().decodeBytes(bytes);
  final metadata = jsonDecode(
    utf8.decode(archive.findFile('release.json')!.content),
  );
  if (metadata['format'] != 1 ||
      metadata['target'] != cliTarget ||
      metadata['version'] != entry['version'] ||
      metadata['revision'] != entry['revision'] ||
      metadata['updateKey'] != entry['updateKey'] ||
      policy?.root != entry['updateKey']) {
    throw StateError('Release metadata does not match the build for $name.');
  }
  final executable = Platform.isWindows ? 'devolve.exe' : 'devolve';
  final file = archive.findFile(executable)!;
  final temp = await Directory.systemTemp.createTemp('devolve-verify-');
  try {
    final binary = File.fromUri(temp.uri.resolve(executable));
    await binary.writeAsBytes(file.content);
    if (!Platform.isWindows) {
      if (file.mode & 0x40 == 0) throw StateError('Missing executable bit.');
      await Process.run('chmod', ['700', binary.path]);
    }
    final result = await Process.run(binary.path, ['version', '--json']);
    if (result.exitCode != 0) throw StateError('CLI failed: ${result.stderr}');
    final actual = jsonDecode(result.stdout as String);
    if (actual['version'] != entry['version'] ||
        actual['target'] != cliTarget ||
        actual['revision'] != entry['revision'] ||
        actual['updateKey'] != entry['updateKey'] ||
        (Platform.environment['GITHUB_SHA'] != null &&
            actual['revision'] != Platform.environment['GITHUB_SHA'])) {
      throw StateError('Packaged CLI does not match its release metadata.');
    }
    stdout.write(result.stdout);
  } finally {
    await temp.delete(recursive: true);
  }
}
