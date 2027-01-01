import 'package:devolve_publishing/devolve_publishing.dart';

import 'command.dart';

final class GamesCommand extends CliCommand {
  GamesCommand(CliRuntime runtime)
    : super(
        runtime,
        'games',
        'List published games in the signed-in publisher’s repository.',
      ) {
    argParser.addOption(
      'cursor',
      valueHelp: 'CURSOR',
      help: 'Continue from nextCursor in a previous page of up to 50 records.',
    );
  }

  @override
  Future<Json> execute() async {
    final cursor = options.option('cursor');
    if (cursor != null && (cursor.isEmpty || cursor.length > 2048)) {
      usageException('Supply the nextCursor returned by devolve games.');
    }
    return withPublisher((session, repo) async {
      final page = await repo.listings(cursor: cursor);
      final games = <Json>[];
      for (final row in (page['records'] as List).cast<Json>()) {
        final game = row['key'] as String;
        final GameRecord listing;
        try {
          listing = GameListing.fromRecord(object(row['value']));
        } on FormatException {
          continue;
        } on TypeError {
          continue;
        }
        session.observe(repo, game, row);
        games.add({
          'gameRkey': game,
          'name': listing.name,
          'version': ?listing.version,
          'release': ?parseBuildUri(listing.build?.uri)?.key,
          'listingCid': row['cid'],
          'playUrl': row['url'],
          'updatedAt': listing.updatedAt.toUtc().toIso8601String(),
        });
      }
      return {'did': repo.did, 'games': games, 'nextCursor': ?page['cursor']};
    });
  }
}
