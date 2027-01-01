import 'dart:io';

import '../lib/src/updates/windows.dart';

/// Exercise the real after-exit helper on disposable files, including rollback.
Future<void> main(List<String> args) async {
  if (!Platform.isWindows) throw UnsupportedError('Windows only');
  if (args.length == 2) {
    // Keep this process alive and the old file open until the helper starts.
    final installed = File(args.first);
    final handle = await installed.open();
    try {
      await scheduleWindowsUpdate(installed, File(args.last));
    } finally {
      await handle.close();
    }
    return;
  }
  final native = File(args.single);
  final temp = await Directory.systemTemp.createTemp('devolve upgrade ');
  try {
    final installed = File.fromUri(temp.uri.resolve('devolve.exe'));
    for (final rollback in [false, true]) {
      final stage = await temp.createTemp('.devolve-update-');
      final next = File.fromUri(stage.uri.resolve('devolve.exe'));
      await native.copy((rollback ? installed : next).path);
      await (rollback ? next : installed).writeAsString('invalid image');
      final child = await Process.run(Platform.resolvedExecutable, [
        Platform.script.toFilePath(),
        installed.path,
        next.path,
      ]);
      if (child.exitCode != 0) throw StateError(child.stderr.toString());
      for (var i = 0; i < 300 && await stage.exists(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      if (await stage.exists() ||
          (await Process.run(installed.path, ['--version'])).exitCode != 0) {
        throw StateError('Windows update check failed (rollback=$rollback).');
      }
    }
  } finally {
    await temp.delete(recursive: true);
  }
}
