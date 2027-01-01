import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:http/http.dart' as http;

import 'src/admin.dart';
import 'src/operator_context.dart';

const usage = '''Usage: devolve-operator <command> --context NAME [options]

Operator commands (all require an explicit --context)
  login <handle>
  logout
  health
  game inspect <play-url>
  backup status
  http status (--global | --game CATALOG_URI)
  http pause (--global | --game CATALOG_URI) --reason incident|abuse|cost|maintenance
  http resume (--global | --game CATALOG_URI) --revision N
  http audit (--global | --game CATALOG_URI) [--limit N] [--before ID]
  moderation list [--kind did|game]
  moderation block <target> --kind did|game [--note TEXT]
  moderation unblock <target> --kind did|game
  did-web list
  did-web allow <did:web:...> [--note TEXT]
  did-web revoke <did:web:...>

Options
  --context NAME                   Select a configured operator installation (required)
  --config PATH                    Read operator contexts from this JSON file (default ~/.config/devolve/operator.json)
  --json                           Print a JSON result or error
  --help''';

const _commands = <String, (int, List<String>)>{
  'login': (1, []),
  'logout': (0, []),
  'health': (0, []),
  'game inspect': (1, []),
  'backup status': (0, []),
  'http status': (0, ['global', 'game']),
  'http pause': (0, ['global', 'game', 'reason']),
  'http resume': (0, ['global', 'game', 'revision']),
  'http audit': (0, ['global', 'game', 'limit', 'before']),
  'moderation list': (0, ['kind']),
  'moderation block': (1, ['kind', 'note']),
  'moderation unblock': (1, ['kind']),
  'did-web list': (0, []),
  'did-web allow': (1, ['note']),
  'did-web revoke': (1, []),
};

/// Runs a Devolve operator command and returns its process exit code.
Future<int> run(
  List<String> arguments, {
  http.Client? httpClient,
  StringSink? out,
  StringSink? err,
}) async {
  final outSink = out ?? stdout;
  final errSink = err ?? stderr;
  final parser = ArgParser();
  for (final flag in ['json', 'help', 'global']) {
    parser.addFlag(flag, negatable: false, abbr: flag == 'help' ? 'h' : null);
  }
  for (final option in [
    'context',
    'config',
    'note',
    'kind',
    'game',
    'reason',
    'limit',
    'before',
    'revision',
  ]) {
    parser.addOption(option);
  }
  final bool json = arguments.contains('--json');
  final client = httpClient ?? http.Client();
  try {
    final opts = parser.parse(arguments);
    final rest = opts.rest;
    if (rest.isEmpty || opts.flag('help')) {
      outSink.writeln(usage);
      return 0;
    }
    final verb = _commands.keys.where((name) {
      final words = name.split(' ');
      return rest.length >= words.length &&
          rest.take(words.length).join(' ') == name;
    }).firstOrNull;
    if (verb == null) {
      throw const PublishingException(
        'Unknown command. Run devolve-operator --help.',
      );
    }
    final args = rest.skip(verb.split(' ').length).toList();
    final (count, flags) = _commands[verb]!;
    if (args.length != count) {
      throw const PublishingException(
        'Invalid arguments. Run devolve-operator --help.',
      );
    }
    for (final option in opts.options) {
      if (opts.wasParsed(option) &&
          !['json', 'context', 'config', ...flags].contains(option)) {
        throw PublishingException('--$option is unavailable for this command.');
      }
    }
    final httpCommand = verb.startsWith('http ')
        ? _httpCommand(verb.substring(5), opts)
        : null;
    final context = await OperatorContext.load(
      opts.option('context'),
      opts.option('config'),
    );
    final admin = Admin(context, client);
    final Json result = switch (verb) {
      'login' => await admin.auth.login(args.single, (url) async {
        errSink.writeln(
          'Open this URL in a browser on this machine to sign in:',
        );
        errSink.writeln(url);
        if (Platform.isWindows) return;
        try {
          await Process.start(Platform.isMacOS ? 'open' : 'xdg-open', [
            url.toString(),
          ], mode: ProcessStartMode.detached);
        } on ProcessException {
          // The operator can open the displayed URL manually.
        }
      }),
      'logout' => await admin.auth.logout(),
      'health' => await admin.health(),
      'http status' ||
      'http pause' ||
      'http resume' ||
      'http audit' => await admin.workerHttp(httpCommand!),
      'game inspect' => await admin.inspect(args.single),
      'backup status' => await admin.backups(),
      'moderation list' => await admin.moderationList(
        kind: opts.option('kind'),
      ),
      'moderation block' => await admin.moderationBlock(
        kind:
            opts.option('kind') ??
            (throw const PublishingException('--kind (did|game) is required.')),
        target: args.single,
        note: opts.option('note'),
      ),
      'moderation unblock' => await admin.moderationUnblock(
        kind:
            opts.option('kind') ??
            (throw const PublishingException('--kind (did|game) is required.')),
        target: args.single,
      ),
      'did-web list' => await admin.didWebList(),
      'did-web allow' => await admin.didWebAllow(
        args.single,
        note: opts.option('note'),
      ),
      'did-web revoke' => await admin.didWebRevoke(args.single),
      _ => throw StateError('Unknown operator command.'),
    };
    if (result['warnings'] case final List warnings) {
      for (final warning in warnings) {
        errSink.writeln('WARNING: $warning');
      }
    }
    final output = {...context.label, ...result};
    if (json) {
      outSink.writeln(jsonEncode(output));
    } else {
      for (final item in output.entries) {
        final value = item.value;
        outSink.writeln(
          '${item.key.padRight(14)}${value is Map || value is List ? const JsonEncoder.withIndent('  ').convert(value) : value}',
        );
      }
    }
    return result['ok'] == false ? 2 : 0;
  } catch (error) {
    final text = message(error);
    final detail = error is PublishingException ? error.detail : null;
    if (json) {
      outSink.writeln(
        jsonEncode({'error': text, if (detail != null) 'detail': detail}),
      );
    } else {
      errSink.writeln(text);
    }
    return 1;
  } finally {
    if (httpClient == null) client.close();
  }
}

Json _httpCommand(String action, ArgResults opts) {
  final game = opts.option('game');
  if (opts.flag('global') == (game != null)) {
    throw const PublishingException(
      'Specify exactly one of --global or --game CATALOG_URI.',
    );
  }
  if (game != null) {
    final parts = game.startsWith('at://')
        ? game.substring(5).split('/')
        : const <String>[];
    if (parts.length != 3 ||
        !validDid(parts[0]) ||
        parts[1] != catalogCollection ||
        !isGameKey(parts[2])) {
      throw const PublishingException('Use the full game catalog AT URI.');
    }
  }
  final reason = opts.option('reason');
  if (action == 'pause' &&
      !{'incident', 'abuse', 'cost', 'maintenance'}.contains(reason)) {
    throw const PublishingException(
      'Use --reason incident, abuse, cost or maintenance.',
    );
  }
  final body = <String, dynamic>{
    'action': action,
    'target': game ?? 'global',
    'reason': ?reason,
  };
  for (final name in ['revision', 'limit', 'before']) {
    if (!opts.wasParsed(name) && !(action == 'resume' && name == 'revision'))
      continue;
    final value = int.tryParse(opts.option(name) ?? '', radix: 10);
    if (value == null ||
        value < (name == 'revision' ? 0 : 1) ||
        (name == 'limit' && value > 100)) {
      throw PublishingException('Missing or invalid --$name.');
    }
    body[name] = value;
  }
  return body;
}
