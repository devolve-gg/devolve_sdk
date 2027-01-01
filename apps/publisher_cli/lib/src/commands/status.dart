import 'package:devolve_publishing/devolve_publishing.dart';

import '../failure.dart';
import 'command.dart';

final class StatusCommand extends CliCommand {
  StatusCommand(CliRuntime runtime)
    : super(
        runtime,
        'status',
        'Read the current public listing and latest local preview.',
        argument: 'game',
      );

  @override
  Future<Json> execute() async {
    final game = gameId(options.rest.single);
    return withPublisher((session, repo) async {
      final current = await session.currentListing(repo, game);
      final draft = session.drafts.latest(repo.did, game);
      Json? preview;
      if (draft != null) {
        try {
          final release = await session.forPreview(repo, draft);
          preview = await release.describe(
            game,
            draft.release,
            storageDid: draft.buildDid,
          );
        } catch (error) {
          final failure = CliFailure.from(error);
          preview = {
            'error': failure.message,
            'code': failure.code,
            'release': draft.release,
          };
        }
      }
      return {
        'gameRkey': game,
        'did': repo.did,
        'published': current != null,
        'listing': current,
        'preview': preview,
        if (draft != null) 'draftId': draft.draftId,
      };
    });
  }
}
