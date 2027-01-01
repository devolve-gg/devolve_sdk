import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:devolve_publishing/devolve_publishing.dart';

import '../failure.dart';
import '../version.dart';
import 'windows.dart';

final binaryName = Platform.isWindows ? 'devolve.exe' : 'devolve';

bool _matches(dynamic data, Json release, String key) =>
    data is Json &&
    data['version'] == release['latest'] &&
    data['revision'] == release['revision'] &&
    data['target'] == cliTarget &&
    data['updateKey'] == key;

List<int> releaseBinary(List<int> bytes, Json release, String key) {
  if (key.isEmpty ||
      release['verified'] != true ||
      sha256.convert(bytes).toString() != release['sha256']) {
    throw const CliFailure(
      'update_integrity',
      'CLI archive checksum or signature check failed.',
    );
  }
  // Only read these exact members. No archive paths or modes reach the filesystem.
  final archive = ZipDecoder().decodeBytes(bytes);
  final meta = archive.findFile('release.json');
  final binary = archive.findFile(binaryName);
  if (meta == null ||
      !meta.isFile ||
      meta.isSymbolicLink ||
      meta.size > 1024 ||
      binary == null ||
      !binary.isFile ||
      binary.isSymbolicLink ||
      binary.size <= 0 ||
      binary.size > 128 * 1024 * 1024) {
    throw const CliFailure('update_integrity', 'Invalid CLI release archive.');
  }
  final data = jsonDecode(utf8.decode(meta.content));
  if (!_matches(data, release, key) || data['format'] != 1) {
    throw const CliFailure(
      'update_integrity',
      'CLI archive does not match this release.',
    );
  }
  return binary.content;
}

Future<Json> _version(File file) async {
  final process = await Process.start(file.absolute.path, [
    'version',
    '--json',
  ]);
  final timer = Timer(
    const Duration(seconds: 15),
    () => process.kill(ProcessSignal.sigkill),
  );
  try {
    final output = process.stdout.transform(utf8.decoder).join();
    unawaited(process.stderr.drain<void>());
    final value = jsonDecode(await output);
    if (await process.exitCode == 0 && value is Json) return value;
    throw const FormatException();
  } catch (_) {
    throw const CliFailure(
      'update_invalid',
      'CLI executable failed its version check.',
    );
  } finally {
    timer.cancel();
  }
}

Future<Json> installRelease(
  List<int> bytes,
  Json release,
  File installed, {
  String key = updateKey,
}) async {
  final content = releaseBinary(bytes, release, key);
  final stage = await installed.parent.createTemp('.devolve-update-');
  var keep = false;
  try {
    final next = File.fromUri(stage.uri.resolve(binaryName));
    await next.writeAsBytes(content, flush: true);
    if (!Platform.isWindows) {
      final mode = await Process.run('/bin/chmod', ['755', next.path]);
      if (mode.exitCode != 0)
        throw StateError('Could not make the update executable.');
    }
    Future<void> verify(File file) async {
      if (!_matches(await _version(file), release, key)) {
        throw const CliFailure(
          'update_invalid',
          'Unexpected CLI version, platform or update key.',
        );
      }
    }

    await verify(next);
    if (Platform.isWindows) {
      await scheduleWindowsUpdate(installed, next);
      keep = true;
      return {
        'pending': true,
        'message':
            'Update scheduled after exit. Run devolve --version to confirm.',
      };
    }
    await replaceUnix(
      installed,
      next,
      verify,
      preserveBackup: () => keep = true,
    );
    return {'installed': release['latest']};
  } finally {
    if (!keep) await stage.delete(recursive: true);
  }
}

/// Stage and backup share the installation filesystem so both renames are atomic.
Future<void> replaceUnix(
  File installed,
  File next,
  Future<void> Function(File) verify, {
  required void Function() preserveBackup,
}) async {
  final lock = await File(
    '${installed.path}.update.lock',
  ).open(mode: FileMode.append);
  try {
    await lock.lock();
    final current = await _version(installed);
    if (current['version'] != cliVersion ||
        current['revision'] != cliRevision ||
        current['updateKey'] != versionInfo['updateKey']) {
      throw const CliFailure(
        'conflict',
        'The installed CLI changed. Run update again.',
      );
    }
    final backup = await installed.copy(
      next.parent.uri.resolve('previous').toFilePath(),
    );
    await next.rename(installed.path);
    try {
      await verify(installed);
    } catch (_) {
      try {
        await backup.rename(installed.path);
      } on FileSystemException {
        preserveBackup();
        throw CliFailure(
          'update_recovery',
          'Restore the previous CLI from ${backup.path}.',
        );
      }
      throw const CliFailure(
        'update_rollback',
        'Update failed. Restored the previous CLI.',
      );
    }
  } finally {
    await lock.close();
  }
}
