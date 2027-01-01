import 'dart:io';

import 'package:devolve_publisher_cli/src/build_folder.dart';
import 'package:test/test.dart';

void main() {
  test(
    'local folder check rejects credentials embedded in a binary asset',
    () async {
      final dir = await Directory.systemTemp.createTemp('devolve-build-');
      addTearDown(() => dir.delete(recursive: true));
      await File('${dir.path}/index.html').writeAsString('<html></html>');
      const sample = 'AKIAIOSFODNN7EXAMPLE';
      await File(
        '${dir.path}/level.glb',
      ).writeAsBytes([0xff, 0, ...sample.codeUnits, 0]);
      await expectLater(
        readBuild(dir.path),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            allOf(contains('level.glb'), isNot(contains(sample))),
          ),
        ),
      );
    },
  );

  test(
    'folder check rejects a source tree and excludes compiler metadata',
    () async {
      final dir = await Directory.systemTemp.createTemp('devolve-build-');
      addTearDown(() => dir.delete(recursive: true));
      await File('${dir.path}/index.html').writeAsString('<html></html>');
      await File('${dir.path}/index.js.map').writeAsString('unused');
      expect((await readBuild(dir.path)).build.files.keys, ['index.html']);
      await Directory('${dir.path}/node_modules').create();
      await expectLater(readBuild(dir.path), throwsFormatException);
    },
  );
}
