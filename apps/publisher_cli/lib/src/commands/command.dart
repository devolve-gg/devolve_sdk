import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:http/http.dart' as http;

import '../cli_io.dart';
import '../context.dart';
import '../publisher_session.dart';

/// The dispatcher owns the HTTP client and routes all output through [io].
final class CliRuntime {
  CliRuntime(this.io);
  final CliIO io;
  http.Client? _client;
  http.Client get client => _client ??= http.Client();
  void close() => _client?.close();
}

abstract class CliCommand extends Command<Json?> {
  CliCommand(
    this.runtime,
    this.name,
    this.description, {
    this.argument,
    this.optional = false,
  });

  final CliRuntime runtime;
  CliIO get io => runtime.io;
  http.Client get client => runtime.client;
  ArgResults get options => argResults!;
  String? get config => globalResults!.option('config');
  late final Future<Context> context = Context.load(
    config,
  ).then((value) => value!);

  @override
  final String name;
  @override
  final String description;
  final String? argument;
  final bool optional;

  @override
  String get invocation {
    if (subcommands.isNotEmpty) return super.invocation;
    final value = argument == null
        ? ''
        : optional
        ? ' [$argument]'
        : ' <$argument>';
    return super.invocation.replaceFirst(' [arguments]', value + ' [options]');
  }

  @override
  void printUsage() => io.help(usage);

  @override
  Future<Json?> run() async {
    final args = options.rest;
    if (argument == null && args.isNotEmpty) {
      usageException(
        '$name does not take positional arguments (got: ${args.join(' ')}).',
      );
    }
    if (argument != null) {
      if (args.isEmpty && !optional) {
        usageException('Missing required argument <$argument> for $name.');
      }
      if (args.length > 1) {
        usageException(
          'Expected at most 1 argument (<$argument>) for $name, got ${args.length}.',
        );
      }
    }
    return execute();
  }

  /// Long-running commands can emit their result on startup and return null.
  Future<Json?> execute();

  void addManualAuthorization() => argParser.addFlag(
    'no-browser',
    negatable: false,
    help: 'Print the sign-in link for manual approval on this machine.',
  );

  void addGameOption({bool required = false}) => argParser.addOption(
    'game',
    valueHelp: 'ID',
    help: required ? 'Required game ID.' : 'Select a specific game ID.',
  );

  String gameId(String? input) {
    if (input == null || !isGameKey(input)) {
      usageException(
        'Supply the game’s 13-character ID or reverse-domain ID (e.g. gg.devolve.mygame).',
      );
    }
    return input;
  }

  Future<void> authorize(Uri uri) => io.authorize(
    uri,
    manual:
        options.options.contains('no-browser') && options.flag('no-browser'),
  );

  Future<Json> withSession(
    Future<Json> Function(PublisherSession) action,
  ) async {
    final installation = await context;
    final result = await PublisherSession.use(
      installation,
      client,
      action,
      open: authorize,
      nonInteractive: io.nonInteractive,
    );
    return {...installation.label, ...result};
  }

  Future<Json> withPublisher(
    Future<Json> Function(PublisherSession, ReleaseRepository) action,
  ) => withSession(
    (session) async => action(session, await session.repository()),
  );
}

/// A parent command has no independent action. CommandRunner requires a child.
final class CommandGroup extends CliCommand {
  CommandGroup(
    super.runtime,
    super.name,
    super.description,
    List<CliCommand> children,
  ) {
    for (final child in children) {
      addSubcommand(child);
    }
  }

  @override
  Future<Json> execute() => usageException('Choose a subcommand.');
}
