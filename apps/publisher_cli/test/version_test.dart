import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:devolve_publisher_cli/devolve_publisher_cli.dart' as cli;
import 'package:devolve_publisher_cli/src/commands/update.dart';
import 'package:devolve_publisher_cli/src/failure.dart';
import 'package:devolve_publisher_cli/src/version.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../tool/bundle_agent.dart' show archiveMetadata;

void main() {
  final origin = Uri.https('publisher.example.org');
  final metadata = {
    'format': 1,
    'version': cliVersion,
    'target': cliTarget,
    'revision': 'a' * 40,
  };
  final entry = {
    ...metadata,
    'file': 'devolve-$cliTarget.zip',
    'sha256': 'a' * 64,
  };

  test(
    'version commands agree with the package without reading configuration',
    () async {
      expect(
        await File('pubspec.yaml').readAsLines(),
        contains('version: $cliVersion'),
      );
      for (final command in ['version', '--version']) {
        final out = StringBuffer();
        expect(
          await cli.run([
            command,
            '--json',
            '--config',
            'pubspec.yaml',
          ], output: out),
          0,
        );
        expect(jsonDecode(out.toString()), versionInfo);
      }
    },
  );

  test('prebuilt ZIPs retain their own version and platform', () {
    final archive = Archive();
    List<int> zip() => ZipEncoder().encodeBytes(archive);
    archive.addFile(ArchiveFile.string('LICENSE', 'license'));
    expect(archiveMetadata(zip(), cliTarget), isEmpty);
    archive.addFile(
      ArchiveFile.string(
        'release.json',
        jsonEncode({...metadata, 'version': '1.9.1'}),
      ),
    );
    expect(archiveMetadata(zip(), cliTarget)['version'], '1.9.1');
    expect(() => archiveMetadata(zip(), 'other'), throwsFormatException);
  });

  Future<Map<String, dynamic>> check(Map data, {int status = 200}) =>
      checkUpdate(
        MockClient((request) async {
          expect(request.url, origin.resolve('/agents/publish/downloads.json'));
          expect(request.method, 'GET');
          expect(request.followRedirects, false);
          expect(request.headers.containsKey('authorization'), false);
          return http.Response(jsonEncode({cliTarget: data}), status);
        }),
        origin,
      );

  test(
    'compare versions by precedence and pin the URL to the publisher',
    () async {
      final update = await check({...entry, 'version': '10.1.0'});
      expect(update['updateAvailable'], true);
      expect(
        update['download'],
        '${origin.origin}/agents/publish/devolve-$cliTarget.zip',
      );
      expect(update['sha256'], entry['sha256']);
      for (final version in [
        cliVersion,
        '$cliVersion+build.5',
        '$cliVersion-beta.1',
        '0.0.1',
      ]) {
        final result = await check({...entry, 'version': version});
        expect(result['updateAvailable'], false);
        expect(result.containsKey('download'), false);
      }
    },
  );

  test('reject missing, redirected or malformed update metadata', () async {
    await expectLater(check({}), throwsA(isA<CliFailure>()));
    await expectLater(check(entry, status: 302), throwsA(isA<CliFailure>()));
    for (final changes in [
      {'format': 2},
      {'version': 'invalid'},
      {'file': 'https://other.example.com/a.zip'},
      {'sha256': 'invalid'},
    ]) {
      await expectLater(check({...entry, ...changes}), throwsFormatException);
    }
  });
}
