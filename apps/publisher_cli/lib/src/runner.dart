import 'package:args/command_runner.dart';
import 'package:devolve_publishing/devolve_publishing.dart';

import 'cli_io.dart';
import 'commands/agent_publish.dart';
import 'commands/check.dart';
import 'commands/command.dart';
import 'commands/doctor.dart';
import 'commands/games.dart';
import 'commands/init.dart';
import 'commands/login.dart';
import 'commands/logout.dart';
import 'commands/preview.dart';
import 'commands/publish.dart';
import 'commands/realtime.dart';
import 'commands/releases.dart';
import 'commands/rollback.dart';
import 'commands/secret.dart';
import 'commands/serve.dart';
import 'commands/set_host.dart';
import 'commands/status.dart';
import 'commands/unpublish.dart';
import 'commands/update.dart';
import 'commands/version.dart';
import 'commands/whoami.dart';
import 'commands/world.dart';
import 'version.dart';

final class PublisherRunner extends CommandRunner<Json?> {
  PublisherRunner(this.runtime)
    : super(
        'devolve',
        'Publish games and player-authored records using AT Protocol.',
        usageLineLength: 88,
      ) {
    argParser
      ..addFlag(
        'version',
        negatable: false,
        help: 'Print the CLI version and exit.',
      )
      ..addFlag(
        'json',
        negatable: false,
        help: 'Write a single JSON result or error to stdout.',
      )
      ..addFlag(
        'non-interactive',
        negatable: false,
        help: 'Never prompt or open a browser. Require existing authorization.',
      )
      ..addOption(
        'config',
        valueHelp: 'PATH',
        help: 'Use this publisher CLI config file.',
      );

    addCommand(DoctorCommand(runtime));
    addCommand(VersionCommand(runtime));
    addCommand(UpdateCommand(runtime));
    addCommand(InitCommand(runtime));
    addCommand(ServeCommand(runtime));
    addCommand(SetHostCommand(runtime));
    addCommand(LoginCommand(runtime));
    addCommand(WhoamiCommand(runtime));
    addCommand(LogoutCommand(runtime));
    addCommand(CheckCommand(runtime));
    addCommand(PreviewCommand(runtime));
    addCommand(PublishCommand(runtime));
    addCommand(GamesCommand(runtime));
    addCommand(ReleasesCommand(runtime));
    addCommand(RollbackCommand(runtime));
    addCommand(StatusCommand(runtime));
    addCommand(UnpublishCommand(runtime));
    addCommand(
      CommandGroup(runtime, 'agent', 'Publish player-authored records.', [
        AgentPublishCommand(runtime),
      ]),
    );
    addCommand(
      CommandGroup(runtime, 'world', 'Manage official publisher Worlds.', [
        WorldCreateCommand(runtime),
        WorldUpdateCommand(runtime),
        WorldListCommand(runtime),
        WorldPauseCommand(runtime),
        WorldResumeCommand(runtime),
        WorldDeleteCommand(runtime),
      ]),
    );
    addCommand(
      CommandGroup(runtime, 'realtime', 'Manage Managed Realtime game grants.', [
        RealtimeToggleCommand(
          runtime,
          'enable',
          'Enable Managed Realtime hosting for a game.',
          enabled: true,
        ),
        RealtimeToggleCommand(
          runtime,
          'disable',
          'Disable Managed Realtime hosting for a game.',
          enabled: false,
        ),
        RealtimeListCommand(runtime),
      ]),
    );
    addCommand(
      CommandGroup(runtime, 'secret', 'Manage world worker secrets.', [
        SecretCommand(
          runtime,
          'set',
          'Approve a key for the published worker’s destinations.',
        ),
        SecretCommand(runtime, 'list', 'List configured secret names.'),
        SecretCommand(runtime, 'remove', 'Revoke a configured secret.'),
      ]),
    );
  }

  final CliRuntime runtime;

  @override
  void printUsage() => runtime.io.help(usage);
}

String get usage => PublisherRunner(CliRuntime(CliIO())).usage;

/// Runs a single invocation. Only the runner owns output, errors and exit codes.
Future<int> run(
  List<String> arguments, {
  StringSink? output,
  StringSink? diagnostics,
}) async {
  final io = CliIO(output: output, diagnostics: diagnostics);
  final runtime = CliRuntime(io);
  try {
    // Preserve machine-readable errors even when option parsing fails.
    io.json = arguments.takeWhile((arg) => arg != '--').contains('--json');
    final runner = PublisherRunner(runtime);
    final options = runner.parse(arguments);
    io.json = options.flag('json');
    io.nonInteractive = options.flag('non-interactive');
    if (options.flag('version')) {
      if (options.command != null || options.rest.isNotEmpty) {
        throw UsageException('Use --version without a command.', runner.usage);
      }
      if (io.json) {
        io.result(versionInfo);
      } else {
        io.out.writeln('devolve $cliVersion ($cliTarget, $cliRevision)');
      }
      return 0;
    }
    final result = await runner.runCommand(options);
    if (result == null)
      return 0; // Help or a command that already wrote its result.
    io.result(result);
    return result['ok'] == false ? 2 : 0;
  } catch (error) {
    io.report(error);
    return 1;
  } finally {
    runtime.close();
  }
}
