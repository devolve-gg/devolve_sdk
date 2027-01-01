import 'package:devolve_publishing/devolve_publishing.dart';

import '../worker_secrets.dart';
import 'command.dart';

final class SecretCommand extends CliCommand {
  SecretCommand(CliRuntime runtime, String action, String description)
    : super(
        runtime,
        action,
        description,
        argument: action == 'list' ? null : 'name',
      ) {
    addGameOption(required: true);
    addManualAuthorization();
    if (action == 'set') {
      argParser.addOption(
        'daily-limit',
        valueHelp: 'N',
        help:
            'Maximum calls per UTC day (default $defaultWorkerSecretDailyLimit).',
      );
    }
  }

  @override
  Future<Json> execute() async {
    final game = gameId(options.option('game'));
    io.requireInteraction(
      'Managing worker secrets requires interactive authorization.',
    );
    return withPublisher(
      (session, repo) => manageWorkerSecret(
        client: client,
        host: session.context.appview,
        publisher: repo.did,
        game: game,
        action: name,
        dailyLimit: name == 'set' ? options.option('daily-limit') : null,
        name: options.rest.firstOrNull,
        open: authorize,
        read: (did, collection, key) async =>
            (await session.builds.forRead(did, repo) ?? repo).read(
              collection,
              key,
            ),
      ),
    );
  }
}
