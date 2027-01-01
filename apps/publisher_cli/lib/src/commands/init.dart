import 'dart:convert';
import 'dart:io';

import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:path/path.dart' as path;

import '../build_folder.dart';
import '../failure.dart';
import 'command.dart';

final class InitCommand extends CliCommand {
  InitCommand(CliRuntime runtime)
    : super(
        runtime,
        'init',
        'Create a starter devolve.json in an existing browser build. Defaults to the current folder.',
        argument: 'folder',
        optional: true,
      ) {
    addGameOption();
    argParser
      ..addOption(
        'name',
        valueHelp: 'TITLE',
        help: 'Game title. Defaults to the folder or project name.',
      )
      ..addOption(
        'entry',
        valueHelp: 'PAGE',
        help:
            'Relative HTML page. Defaults to index.html or the first HTML file.',
      );
  }

  @override
  Future<Json> execute() async {
    final root = await Directory(
      options.rest.firstOrNull ?? '.',
    ).resolveSymbolicLinks();
    final file = File(path.join(root, 'devolve.json'));
    const exists = CliFailure(
      'conflict',
      'devolve.json already exists. Edit it or run devolve check.',
    );
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw exists;
    }
    final folder = path.basename(root);
    final project = const {'dist', 'build', 'out'}.contains(folder)
        ? path.basename(path.dirname(root))
        : folder == 'web' && path.basename(path.dirname(root)) == 'build'
        ? path.basename(path.dirname(path.dirname(root)))
        : folder;
    final title = options.option('name')?.trim() ?? project;
    final selectedGame = options.option('game');
    String game;
    if (selectedGame != null) {
      game = gameId(selectedGame);
    } else if (io.canPrompt) {
      game = await _chooseGameId(title);
    } else {
      game = tid();
    }
    final manifest = {
      'format': 1,
      'game': game,
      'name': title,
      'entry': ?options.option('entry'),
    };
    final bytes = utf8.encode(
      '${const JsonEncoder.withIndent('  ').convert(manifest)}\n',
    );
    final build = (await readBuild(root, initialManifest: bytes)).build;
    try {
      await file.create(exclusive: true);
    } on PathExistsException {
      throw exists;
    }
    await file.writeAsBytes(bytes, flush: true);
    return {
      'ok': true,
      'game': game,
      'manifest': file.path,
      'name': title,
      'entry': build.entry,
    };
  }

  static String _slugify(String title, {int maxLength = 48}) {
    var slug = title
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    if (maxLength > 0 && slug.length > maxLength) {
      slug = slug.substring(0, maxLength).replaceAll(RegExp(r'-+$'), '');
    }
    return slug.isEmpty ? 'game' : slug;
  }

  Future<String?> _resolvedHandle() async {
    try {
      final result = await withPublisher((session, repo) async {
        final profile = await HttpIdentityResolver(
          httpClient: client,
        ).resolve(repo.did).timeout(const Duration(seconds: 6));
        return {
          'handle': profile.handle == 'handle.invalid' ? null : profile.handle,
        };
      });
      return result['handle'] as String?;
    } on CliFailure {
      return null;
    } on Exception {
      return null;
    }
  }

  Future<String> _chooseGameId(String title) async {
    io.err.writeln('No game ID is set in devolve.json yet.');
    final handle = await _resolvedHandle();
    final prefix = reverseDomainPrefix(handle);
    if (prefix != null && handle != null) {
      final remaining = 128 - prefix.length - 1;
      final slug = _slugify(title, maxLength: remaining > 48 ? 48 : remaining);
      final candidate = '$prefix.$slug';
      final suggested = isReverseDomainGameKey(candidate)
          ? candidate
          : '$prefix.game';
      while (true) {
        final answer = io.prompt(
          'Game ID [$suggested] (or type "e" to pick an existing game): ',
        );
        if (answer == null || answer.isEmpty) {
          io.err.writeln('Using game ID: $suggested');
          return suggested;
        }
        final lowered = answer.toLowerCase();
        if (lowered == 'e' || lowered == 'existing') {
          final existing = await _pickExistingGame();
          if (existing != null) return existing;
          return suggested;
        }
        if (isGameKey(answer) && handleOwnsGameKey(handle, answer)) {
          return answer;
        }
        io.err.writeln(
          'Enter a valid ID under "$prefix.<name>" (matching @$handle), a 13-character TID, or "e".',
        );
      }
    }
    io.err.writeln(
      'Sign in with devolve login first to use a reverse-domain game ID.',
    );
    final choice = io
        .prompt('Create a (n)ew TID game ID or select an (e)xisting game? [n/e] ')
        ?.toLowerCase();
    if (choice == 'e' || choice == 'existing') {
      final existing = await _pickExistingGame();
      if (existing != null) return existing;
    }
    final generated = tid();
    io.err.writeln('Generated new game ID: $generated');
    return generated;
  }

  Future<String?> _pickExistingGame() async {
    try {
      final result = await withPublisher((session, repo) async {
        final page = await repo.listings();
        final games = <Json>[];
        for (final row in (page['records'] as List).cast<Json>()) {
          final key = row['key'] as String;
          try {
            final listing = GameListing.fromRecord(object(row['value']));
            games.add({
              'gameRkey': key,
              'name': listing.name,
              if (listing.version != null) 'version': listing.version,
            });
          } on FormatException {
            continue;
          } on TypeError {
            continue;
          }
        }
        return {'games': games};
      });
      final games = (result['games'] as List).cast<Json>();
      if (games.isEmpty) {
        io.err.writeln('No published games found on your account.');
        return null;
      }
      io.err.writeln('Existing games:');
      for (var i = 0; i < games.length; i++) {
        final item = games[i];
        final version = item['version'] is String
            ? ' v${item['version']}'
            : '';
        io.err.writeln(
          '  ${i + 1}. ${item['name']}$version (${item['gameRkey']})',
        );
      }
      final answer = io.prompt(
        'Enter a number (1-${games.length}), or press Enter to create a new game ID: ',
      );
      if (answer == null || answer.isEmpty) return null;
      final index = int.tryParse(answer);
      if (index != null && index >= 1 && index <= games.length) {
        return games[index - 1]['gameRkey'] as String;
      }
      io.err.writeln('Invalid selection. Creating a new game ID instead.');
      return null;
    } on CliFailure catch (error) {
      if (error.code == 'auth_required') {
        io.err.writeln(
          'Not signed in. Run devolve login first to pick an existing game, or use devolve init --game <ID>.',
        );
        return null;
      }
      rethrow;
    }
  }
}
