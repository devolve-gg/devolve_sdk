import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:path/path.dart' as paths;

Future<String?> defaultBuildFolder() async {
  if (await File('devolve.json').exists()) return '.';
  if (await File(paths.join('dist', 'devolve.json')).exists()) return 'dist';
  return null;
}

Future<String?> manifestGameId({String? folder}) async {
  final candidates = folder != null
      ? [paths.join(folder, 'devolve.json')]
      : ['devolve.json', paths.join('dist', 'devolve.json')];
  for (final candidate in candidates) {
    final file = File(candidate);
    if (!await file.exists()) continue;
    try {
      final decoded = jsonDecode(await file.readAsString());
      final raw = decoded is Map ? decoded['game'] : null;
      if (raw is String && isGameKey(raw)) return raw;
    } on FormatException {
      // Let full validation surface malformed manifests during build inspection.
    }
  }
  return null;
}

Future<bool> writeManifestGameId(String folder, String game) async {
  final file = File(paths.join(folder, 'devolve.json'));
  if (!await file.exists()) return false;
  final decoded = jsonDecode(await file.readAsString());
  if (decoded is! Map<String, dynamic>) return false;
  if (decoded['game'] == game) return true;
  if (decoded['game'] != null) return false;
  final updated = <String, dynamic>{
    if (decoded.containsKey('format')) 'format': decoded['format'],
    'game': game,
    for (final entry in decoded.entries)
      if (entry.key != 'format' && entry.key != 'game') entry.key: entry.value,
  };
  await file.writeAsString(
    '${const JsonEncoder.withIndent('  ').convert(updated)}\n',
    flush: true,
  );
  return true;
}

Json buildReport(ReleaseBuild build) {
  return {
    ...build.report(),
    if (build.largeFiles.isNotEmpty)
      'notice':
          'Bluesky limits blobs to 50 MiB. For larger files, use preview --upload-bundle-to PDS to select storage with a higher limit.',
  };
}

Future<({String root, ReleaseBuild build})> readBuild(
  String directory, {
  Uint8List? initialManifest,
}) async {
  final root = await Directory(directory).resolveSymbolicLinks();
  final snapshot = <ReleaseFile>[];
  Future<void> walk(Directory directory) async {
    await for (final entry in directory.list(followLinks: false)) {
      final path = paths
          .split(paths.relative(entry.path, from: root))
          .join('/');
      if (skipReleasePath(path)) continue;
      validateReleasePath(path);
      if (entry is Directory) {
        await walk(entry);
        continue;
      }
      if (entry is! File)
        throw const FormatException('Choose a build folder without symlinks.');
      if (snapshot.length >= maxFiles + 1)
        throw const FormatException('Too many files in the release.');
      final size = await entry.length();
      snapshot.add(
        ReleaseFile(path, size, () async {
          final file = await entry.open();
          try {
            return await file.read(size + 1);
          } finally {
            await file.close();
          }
        }),
      );
    }
  }

  await walk(Directory(root));
  // Validate the exact proposed manifest before init creates anything on disk.
  if (initialManifest != null) {
    snapshot.add(
      ReleaseFile(
        'devolve.json',
        initialManifest.length,
        () async => initialManifest,
      ),
    );
  }
  return (root: root, build: await inspectRelease(snapshot));
}
