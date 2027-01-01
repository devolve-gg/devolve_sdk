import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:path/path.dart' as path;

import 'capture_picker.dart';

// Leave room for the announcer's smaller link-card thumbnail limit.
const captureByteLimit = 950 * 1024;
const _lifetime = Duration(days: 7);

List<int> screenshotNumbers(String input) {
  final numbers = input.split(',');
  if (numbers.length > maxScreenshots ||
      numbers.toSet().length != numbers.length ||
      numbers.any((n) => !RegExp(r'^[1-8]$').hasMatch(n))) {
    throw const PublishingException(
      'Choose distinct screenshot numbers from 1 to 8, e.g. --screenshots 3,1.',
    );
  }
  return numbers.map(int.parse).toList();
}

/// The random id is attached to exactly one preview row in the host database.
/// Only that row can supply a directory name, never a command-line argument.
class CaptureStore {
  CaptureStore(String home, this.id)
    : directory = Directory(path.join(home, 'state', 'captures', id)) {
    if (!_validId.hasMatch(id)) {
      throw const FormatException('Invalid capture ID.');
    }
  }

  static String newId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  static final _validId = RegExp(r'^[0-9a-f]{32}$');
  final String id;
  final Directory directory;
  File get review => File(path.join(directory.path, 'review.html'));
  File get _index => File(path.join(directory.path, 'shots.json'));
  File _shot(int number) => File(path.join(directory.path, '$number.jpg'));

  static Future<void> expire(String home) async {
    final root = Directory(path.join(home, 'state', 'captures'));
    if (!await root.exists()) return;
    final cutoff = DateTime.now().subtract(_lifetime);
    await for (final entry in root.list(followLinks: false)) {
      if (entry is! Directory ||
          !_validId.hasMatch(path.basename(entry.path))) {
        continue;
      }
      final index = File(path.join(entry.path, 'shots.json'));
      final timestamp = await index.exists() ? index : entry;
      if ((await timestamp.stat()).modified.isBefore(cutoff)) {
        await entry.delete(recursive: true);
      }
    }
  }

  Future<void> save(List<Uint8List> shots, String publishCommand) async {
    if (shots.isEmpty || shots.length > maxScreenshots) {
      throw const FormatException('No usable game screenshots.');
    }
    await directory.create(recursive: true);
    for (final (index, bytes) in shots.indexed) {
      await _shot(index + 1).writeAsBytes(bytes);
    }
    await review.writeAsString(capturePicker(shots.length, publishCommand, id));
    await _index.writeAsString(jsonEncode(shots.map(fileCid).toList()));
  }

  Future<List<HubImage>> read(List<int> numbers, {String? expectedId}) async {
    const stale = PublishingException(
      'Screenshots unavailable or changed. Run preview --capture and use the new picker.',
    );
    if (expectedId != null && expectedId != id) throw stale;
    try {
      final stat = await _index.stat();
      if (stat.size > 1024 ||
          DateTime.now().difference(stat.modified) > _lifetime) {
        throw stale;
      }
      final hashes = jsonDecode(await _index.readAsString());
      if (hashes is! List || hashes.length > maxScreenshots) throw stale;
      final images = <HubImage>[];
      for (final number in numbers) {
        if (number < 1 || number > hashes.length) throw stale;
        final file = await _shot(number).open();
        try {
          final bytes = await file.read(captureByteLimit + 1);
          if (bytes.length > captureByteLimit ||
              bytes.isEmpty ||
              fileCid(bytes) != hashes[number - 1]) {
            throw stale;
          }
          images.add(HubImage(bytes, mimeType: 'image/jpeg'));
        } finally {
          await file.close();
        }
      }
      return images;
    } on FileSystemException {
      throw stale;
    } on FormatException {
      throw stale;
    }
  }

  Future<void> discard() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  }
}
