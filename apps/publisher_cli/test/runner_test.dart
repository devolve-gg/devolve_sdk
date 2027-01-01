import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:devolve_publisher_cli/devolve_publisher_cli.dart' as cli;
import 'package:devolve_publisher_cli/src/failure.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:test/test.dart';

import 'cli_fixture.dart';

void main() {
  const game = 'al5sejmco4lf3';
  final draft = 'a' * 64;
  final cid = 'bafyrei${'a' * 52}';
  late Directory root;
  late File config;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('publisher-runner-');
    addTearDown(() => root.delete(recursive: true));
    // An invalid config proves that help and argument errors run before
    // opening a host, accessing credentials or starting a browser.
    config = await File.fromUri(
      root.uri.resolve('config.json'),
    ).writeAsString('[');
  });

  test(
    'both forms of help describe each command without opening a host',
    () async {
      for (final name in [
        'set-host',
        'doctor',
        'version',
        'update',
        'init',
        'games',
        'releases',
        'rollback',
        'serve',
        'login',
        'whoami',
        'logout',
        'check',
        'preview',
        'publish',
        'status',
        'unpublish',
        'agent',
        'agent publish',
        'world',
        'world create',
        'world list',
        'world pause',
        'world resume',
        'world delete',
        'realtime',
        'realtime enable',
        'realtime disable',
        'realtime list',
      ]) {
        final path = name.split(' ');
        final direct = await invoke([
          '--config',
          config.path,
          ...path,
          '--help',
          '--json',
        ]);
        final help = await invoke(['--json', 'help', ...path]);
        expect(direct, help);
        expect(help['help'], contains('Usage: devolve $name'));
      }
      expect(cli.usage, contains('--non-interactive'));
      expect(
        (await invoke(['publish', '--json', '-h']))['help'],
        contains('--screenshots'),
      );
      expect(
        (await invoke(['check', '--json', '-h']))['help'],
        isNot(contains('--screenshots')),
      );
    },
  );

  test('human usage errors show the relevant command on stderr', () async {
    final output = StringBuffer();
    final diagnostics = StringBuffer();
    expect(
      await cli.run(['preview'], output: output, diagnostics: diagnostics),
      1,
    );
    expect(output.toString(), isEmpty);
    expect(
      diagnostics.toString(),
      contains('Usage: devolve preview [folder]'),
    );
  });

  test(
    'invalid flags, argument counts and combinations return usage',
    () async {
      for (final args in [
        ['unknown'],
        ['update', 'extra'],
        ['preview', 'folder', '--list'],
        ['preview', '--list', '--capture'],
        ['preview', '--list', '--dry-run'],
        ['preview', '--list', '--upload-bundle-to', 'pds.example.com'],
        ['preview', '--list', '--game', 'bad'],
        ['doctor', 'other'],
        ['init', 'one', 'two'],
        ['serve', '--port', '65536'],
        ['serve', '--port', 'invalid'],
        ['agent'],
        ['agent', 'publish', 'record.json'],
        ['check', 'folder', '--yes'],
        ['logout', 'extra'],
        ['preview', 'folder', '--handle', 'example.com'],
        ['preview', 'folder', '--capture', '--no-browser'],
        ['preview', 'folder', '--capture', '--dry-run'],
        ['games', 'extra'],
        ['releases', 'bad-id'],
        ['rollback', game, '--yes'],
        ['rollback', game, '--to', 'bad', '--expect-cid', cid, '--yes'],
        ['rollback', game, '--to', cid, '--expect-cid', 'bad', '--yes'],
        ['preview', 'folder', '--game', 'bad'],
        ['publish', draft, '--capture-id', 'x'],
        ['publish', draft, '--screenshots', '1,1'],
        ['unpublish', game, '--expect-cid', 'bad'],
        ['world'],
        ['world', 'create'],
        ['world', 'create', '--game', game, '--capacity', '0'],
        ['world', 'create', '--game', game, '--capacity', '65'],
        ['world', 'create', '--game', game, '--expires-in', 'bad'],
        ['world', 'pause', '..'],
        ['world', 'resume', game, '--clear-expiry', '--expires-in', '24h'],
        ['world', 'delete', '..'],
        ['realtime'],
        ['realtime', 'enable'],
        ['realtime', 'enable', 'bad-id'],
        ['realtime', 'disable', 'bad-id'],
        ['realtime', 'list', 'extra'],
      ]) {
        final problem = await invoke([
          '--config',
          config.path,
          ...args,
          '--json',
        ], exit: 1);
        expect(problem['code'], 'usage', reason: '$args → $problem');
        expect(problem['error'], isNotEmpty);
      }
    },
  );

  test(
    'automation rejects interactive operations before loading configuration',
    () async {
      for (final args in [
        ['login'],
        ['serve', '--open'],
        ['login', 'example.com', '--no-browser'],
        ['preview', 'folder', '--capture'],
        ['agent', 'publish', 'record.json', '--client', 'https://example.com'],
        ['realtime', 'list', '--no-browser'],
        ['realtime', 'enable', game, '--no-browser'],
      ]) {
        final problem = await invoke([
          '--json',
          '--config',
          config.path,
          ...args,
          '--non-interactive',
        ], exit: 1);
        expect(problem['code'], 'interaction_required', reason: '$args');
      }
    },
  );

  test('non-interactive mode still requires explicit confirmation', () async {
    for (final args in [
      ['publish', draft],
      ['rollback', game, '--to', 'a' * 32, '--expect-cid', cid],
      ['unpublish', game, '--expect-cid', cid],
    ]) {
      final problem = await invoke([
        '--non-interactive',
        '--config',
        config.path,
        ...args,
        '--json',
      ], exit: 1);
      expect(problem['code'], 'confirmation_required');
    }
  });

  test(
    'local checks support JSON and global flags in either position',
    () async {
      final dist = await root.createTemp('dist-');
      await File.fromUri(
        dist.uri.resolve('index.html'),
      ).writeAsString('<p>Game</p>');
      final checked = await invoke([
        '--non-interactive',
        'check',
        dist.path,
        '--json',
      ]);
      expect(checked['ok'], true);
      expect(checked['entry'], 'index.html');
      final record = await File.fromUri(
        root.uri.resolve('record.json'),
      ).writeAsString(r'{"$type":"org.fixture.creation","title":"Review"}');
      await config.writeAsString('{}');
      final agent = await invoke([
        '--json',
        'agent',
        'publish',
        record.path,
        '--config',
        config.path,
        '--non-interactive',
        '--check',
      ]);
      expect(agent['checked'], true);
    },
  );

  test(
    'dry-run validates locally and counts identical file contents once',
    () async {
      final dist = await root.createTemp('dist-');
      for (final file in ['index.html', 'second.html']) {
        await File.fromUri(dist.uri.resolve(file)).writeAsString('game');
      }
      await File.fromUri(
        dist.uri.resolve('devolve.json'),
      ).writeAsString('{"format":1,"name":"Local"}');
      final args = [
        'preview',
        dist.path,
        '--dry-run',
        '--non-interactive',
        '--upload-bundle-to',
        'pds.example.com',
        '--game',
        game,
        '--config',
        config.path,
        '--json',
      ];
      final plan = await invoke(args);
      expect(plan['dryRun'], true);
      expect(plan['public'], false);
      expect(plan['gameRkey'], game);
      expect(plan['requestedPds'], 'https://pds.example.com');
      expect(plan['files'], 2);
      expect(plan['bytes'], 8);
      expect(plan['uniqueBlobs'], 1);
      expect(plan['maxUploadBytes'], 4);
      expect(plan['listing']['name'], 'Local');
      expect(plan['assets'][1]['cid'], fileCid(utf8.encode('game')));
      expect(plan.containsKey('draftId'), false);
      expect(plan['entryAndCriticalTransferBytes'], 4);
      await File.fromUri(
        dist.uri.resolve('game.js'),
      ).writeAsString('hello world;' * 500);
      await File.fromUri(
        dist.uri.resolve('devolve.json'),
      ).writeAsString('{"format":1,"startup":{"critical":["game.js"]}}');
      final optimized = await invoke(args);
      expect(optimized['entryAndCriticalTransferBytes'], lessThan(6000));
      expect(optimized['entryAndCriticalTransferBytes'], greaterThan(4));
      expect(optimized['largestTransfers'].first, 'game.js');
      await File.fromUri(
        dist.uri.resolve('bad.txt'),
      ).writeAsString('-----BEGIN PRIVATE KEY-----');
      expect((await invoke(args, exit: 1))['code'], 'invalid_input');
    },
  );

  test('failure codes use exception types and preserve safe details', () {
    const limit = BlobLimitException('size', detail: {'bytes': 123});
    expect(CliFailure.from(limit).code, 'blob_limit');
    expect(CliFailure.from(limit).detail, {'bytes': 123});
    expect(
      CliFailure.from(const PublishingConflict('changed')).code,
      'conflict',
    );
    expect(
      CliFailure.from(const PublishingException('denied', status: 403)).code,
      'forbidden',
    );
    expect(CliFailure.from(TimeoutException('private')).code, 'timeout');
    expect(CliFailure.from(const SocketException('private')).code, 'network');
    final unexpected = CliFailure.from(Exception('sensitive response'));
    expect(unexpected.code, 'internal');
    expect(unexpected.message, isNot(contains('sensitive')));
  });
}
