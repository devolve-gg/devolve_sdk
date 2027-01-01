import 'package:devolve_publishing/devolve_publishing.dart';

import 'command.dart';

final class ReleasesCommand extends CliCommand {
  ReleasesCommand(CliRuntime runtime)
    : super(
        runtime,
        'releases',
        'Show the live release and publications observed locally for this game on this host.',
        argument: 'game',
      );

  @override
  Future<Json> execute() async {
    final game = gameId(options.rest.single);
    return withPublisher((session, repo) async {
      final current = await session.currentListing(repo, game);
      final cid = current?['cid'] as String?;
      final history = session.releases.history(repo.did, game, cid);
      final publisher = session.publisher(repo);
      return {
        'gameRkey': game,
        'did': repo.did,
        'published': current != null,
        'listingCid': cid,
        'history':
            'Current listing and publications observed by this CLI on this host.',
        if (cid != null &&
            !history.any((publication) => publication.listingCid == cid))
          'notice': 'The live listing has no valid build for this gateway.',
        'releases': [
          for (final item in history)
            {
              ...item.report(cid),
              'preview': publisher
                  .previewUrl(
                    game,
                    item.target.key,
                    storageDid: item.target.did,
                  )
                  .toString(),
            },
        ],
      };
    });
  }
}
