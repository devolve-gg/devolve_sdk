import 'package:devolve_publishing/devolve_publishing.dart';

import '../failure.dart';
import 'command.dart';

final class UnpublishCommand extends CliCommand {
  UnpublishCommand(CliRuntime runtime)
    : super(
        runtime,
        'unpublish',
        'Withdraw a listing. Public builds may remain accessible.',
        argument: 'game',
      ) {
    argParser
      ..addOption(
        'expect-cid',
        valueHelp: 'CID',
        help: 'Optional current listing CID (bafyrei...) from devolve status or releases.',
      )
      ..addFlag(
        'yes',
        negatable: false,
        help: 'Confirm withdrawal of this listing.',
      );
  }

  @override
  Future<Json> execute() async {
    final game = gameId(options.rest.single);
    final cid = options.option('expect-cid');
    if (cid != null && !validRecordCid(cid)) {
      usageException(
        'Use --expect-cid with a valid listing CID (starts with bafyrei...) from devolve status or releases.',
      );
    }
    if (!options.flag('yes')) {
      throw const CliFailure(
        'confirmation_required',
        'Use --yes to confirm withdrawal.',
      );
    }
    return withPublisher(
      (session, repo) => session.publisher(repo).unpublish(game, cid),
    );
  }
}
