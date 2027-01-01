import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:devolve_publisher_cli/src/local_preview.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

import 'cli_fixture.dart' as fixture;

void main() {
  late Directory root;
  late Directory dist;
  File file(String name) => File.fromUri(dist.uri.resolve(name));

  setUp(() async {
    root = await Directory.systemTemp.createTemp('devolve-local-');
    addTearDown(() => root.delete(recursive: true));
    dist = await Directory.fromUri(
      root.uri.resolve('orbit/dist/'),
    ).create(recursive: true);
    await file('index.html').writeAsString('<p>Test game</p>');
  });

  Future<Json> invoke(List<String> args, {int exit = 0}) =>
      fixture.invoke(['--non-interactive', ...args, '--json'], exit: exit);

  test(
    'doctor reports malformed configuration without echoing its contents',
    () async {
      final config = await file('broken.json').writeAsString('private-data');
      final result = await invoke(['doctor', '--config', config.path], exit: 2);
      expect(result['ok'], false);
      expect(result['checks']['configuration']['status'], 'error');
      expect(result['checks']['login']['status'], 'skipped');
      expect(result['checks']['browser'], isNotNull);
      expect(jsonEncode(result), isNot(contains('private-data')));
    },
  );

  test(
    'init infers the project name and preserves an existing manifest',
    () async {
      final result = await invoke(['init', dist.path]);
      final manifest = file('devolve.json');
      expect(result['entry'], 'index.html');
      final original = await manifest.readAsString();
      final decoded = jsonDecode(original) as Map<String, dynamic>;
      expect(decoded['format'], 1);
      expect(decoded['name'], 'orbit');
      expect(decoded['game'], isA<String>());
      expect(isGameKey(decoded['game'] as String), isTrue);
      expect(result['game'], decoded['game']);
      final again = await invoke([
        'init',
        dist.path,
        '--name',
        'Replacement',
      ], exit: 1);
      expect(again['code'], 'conflict');
      expect(await manifest.readAsString(), original);
      final checked = await invoke(['check', dist.path]);
      expect(checked['listing']['name'], 'orbit');
    },
  );

  test('init validates title, entry and build bytes before writing', () async {
    for (final args in [
      ['--name', ' '],
      ['--name', '🌟' * 17],
      ['--entry', 'missing.html'],
    ]) {
      final result = await invoke(['init', dist.path, ...args], exit: 1);
      expect(result['code'], 'invalid_input');
      expect(await file('devolve.json').exists(), isFalse);
    }
    await file('unsafe.txt').writeAsString('-----BEGIN PRIVATE KEY-----');
    await invoke(['init', dist.path], exit: 1);
    expect(await file('devolve.json').exists(), isFalse);
    await expectLater(LocalPreview.start(dist.path), throwsFormatException);
  });

  test('init refuses a manifest symlink', () async {
    final other = await File.fromUri(
      root.uri.resolve('outside.json'),
    ).writeAsString('original');
    await Link(file('devolve.json').path).create(other.path);
    final result = await invoke(['init', dist.path], exit: 1);
    expect(result['code'], 'conflict');
    expect(await other.readAsString(), 'original');
  }, skip: Platform.isWindows);

  test(
    'serve uses the selected HTML page and only serves validated files',
    () async {
      await Directory.fromUri(dist.uri.resolve('game/')).create();
      await file('game/play here.htm').writeAsString('<h1>Play</h1>');
      await file('main.mjs').writeAsString('const value = 1;');
      await file('module.wasm').writeAsBytes([0, 97, 115, 109]);
      await file('.env').writeAsString('hidden');
      await file('main.js.map').writeAsString('source');
      await invoke([
        'init',
        dist.path,
        '--name',
        'Orbit 🌍',
        '--entry',
        'game/play here.htm',
      ]);
      final preview = await LocalPreview.start(dist.path);
      addTearDown(preview.close);
      final url = preview.url;
      expect(url.host, '127.0.0.1');
      expect(url.port, greaterThan(0));
      expect((await http.get(url)).body, '<h1>Play</h1>');
      final script = await http.get(url.resolve('main.mjs?v=2'));
      expect(script.headers['content-type'], 'text/javascript');
      expect(script.headers['cache-control'], 'no-store');
      expect(script.headers['x-content-type-options'], 'nosniff');
      final wasm = await http.head(url.resolve('module.wasm'));
      expect(wasm.headers['content-type'], 'application/wasm');
      expect(wasm.headers['content-length'], '4');
      expect(wasm.bodyBytes, isEmpty);
      for (final name in [
        '.env',
        'main.js.map',
        'devolve.json',
        '../index.html',
        'game%2Fplay%20here.htm',
        'game/',
        'missing',
        '/index.html',
      ]) {
        expect(
          (await http.get(url.resolve(name))).statusCode,
          404,
          reason: name,
        );
      }
      expect((await http.post(url)).statusCode, 405);
      expect(
        (await http.get(url, headers: {'Host': 'other.example'})).statusCode,
        403,
      );
      expect(
        (await http.get(
          url.resolve('main.mjs'),
          headers: {'Service-Worker': 'script'},
        )).statusCode,
        403,
      );
    },
  );

  test(
    'serve announces one JSON URL, needs no account and shuts down on Ctrl+C',
    () async {
      final binary = Platform.environment['DEVOLVE_TEST_BINARY'];
      final home = Directory.fromUri(root.uri.resolve('unused/'));
      final child = await Process.start(
        binary ?? Platform.resolvedExecutable,
        [
          if (binary == null) 'bin/devolve.dart',
          'serve',
          dist.path,
          '--non-interactive',
          '--port',
          '0',
          '--json',
        ],
        environment: {'DEVOLVE_CONFIG_DIR': home.path},
      );
      final done = child.exitCode;
      addTearDown(() async {
        child.kill();
        await done;
      });
      final diagnostics = child.stderr.transform(utf8.decoder).join();
      final lines = StreamIterator(
        child.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
      expect(await lines.moveNext().timeout(const Duration(seconds: 30)), true);
      final ready = object(jsonDecode(lines.current));
      expect(ready['local'], true);
      expect(ready['entry'], 'index.html');
      final url = Uri.parse(ready['url'] as String);
      expect((await http.get(url)).body, '<p>Test game</p>');
      expect(child.kill(ProcessSignal.sigint), true);
      expect(await done.timeout(const Duration(seconds: 5)), 0);
      expect(await lines.moveNext(), false);
      expect(await diagnostics, isEmpty);
      expect(await home.exists(), false);
    },
    timeout: const Timeout(Duration(minutes: 1)),
    skip: Platform.isWindows,
  );

  test(
    'refresh replaces a complete snapshot and recovers from invalid edits',
    () async {
      final preview = await LocalPreview.start(dist.path);
      addTearDown(preview.close);
      final url = preview.url;
      expect((await http.get(url)).body, '<p>Test game</p>');
      await file('index.html').writeAsString('updated');
      await file('new.txt').writeAsString('new asset');
      expect((await http.get(url.resolve('new.txt'))).statusCode, 404);
      await file('devolve.json').writeAsString('{"format":0}');
      expect((await http.get(url)).statusCode, 422);
      expect((await http.get(url.resolve('new.txt'))).statusCode, 404);
      await file('devolve.json').writeAsString('{"format":1}');
      expect((await http.get(url)).body, 'updated');
      expect((await http.get(url.resolve('new.txt'))).body, 'new asset');
      await file('start.htm').writeAsString('new entry');
      await file(
        'devolve.json',
      ).writeAsString('{"format":1,"entry":"start.htm"}');
      expect((await http.get(url)).body, 'new entry');
    },
  );
}
