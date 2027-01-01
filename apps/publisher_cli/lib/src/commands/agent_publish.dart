import 'package:devolve_publishing/devolve_publishing.dart';

import '../agent_publish.dart';
import '../context.dart';
import 'command.dart';

final class AgentPublishCommand extends CliCommand {
  AgentPublishCommand(CliRuntime runtime)
    : super(
        runtime,
        'publish',
        'Check a player-authored record or request approval to publish it.',
        argument: 'record',
      ) {
    argParser
      ..addOption(
        'client',
        valueHelp: 'URL',
        help: 'Release-specific OAuth client URL. Required to publish.',
      )
      ..addFlag(
        'check',
        negatable: false,
        help:
            'Validate locally and optionally check client metadata without approval.',
      )
      ..addOption(
        'handle',
        valueHelp: 'ACCOUNT',
        help: 'Request approval from this account.',
      );
  }

  @override
  Future<Json> execute() async {
    final check = options.flag('check');
    final url = options.option('client');
    if (!check) {
      if (url == null) usageException('Supply --client URL or use --check.');
      io.requireInteraction(
        'Agent publishing requires browser approval. Use --check for automation.',
      );
    }
    final installation = await Context.load(
      config,
      standaloneAgent: config == null,
    );
    final result = await publishAgentRecord(
      options.rest.single,
      client: client,
      gateway: installation?.gateway ?? Uri.parse(agentGatewayOrigin),
      publisher: installation?.publisher ?? Uri.parse(agentPublisherOrigin),
      check: check,
      clientUrl: url == null ? null : Uri.parse(url),
      handle: options.option('handle'),
      show: (link) {
        io.err.writeln('Open this link in your browser to approve the record.');
        io.err.writeln(link);
      },
    );
    return {...?installation?.label, ...result};
  }
}
