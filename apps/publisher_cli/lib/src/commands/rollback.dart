import 'package:devolve_publishing/devolve_publishing.dart';

import '../failure.dart';
import 'command.dart';

final class RollbackCommand extends CliCommand {
  RollbackCommand(CliRuntime runtime)
    : super(
        runtime,
        'rollback',
        'Restore a previously published build and version, preserving the current listing text and images.',
        argument: 'game',
      ) {
    argParser
      ..addOption(
        'to',
        valueHelp: 'RELEASE',
        help:
            'Required release ID or historical listingCid from devolve releases.',
      )
      ..addOption(
        'expect-cid',
        valueHelp: 'CID',
        help: 'Optional current listing CID (bafyrei...) from devolve status or releases.',
      )
      ..addFlag(
        'yes',
        negatable: false,
        help: 'Confirm changing the public release.',
      );
  }

  @override
  Future<Json> execute() async {
    final game = gameId(options.rest.single);
    final target = options.option('to');
    final expected = options.option('expect-cid');
    if (target == null ||
        !(buildKey.hasMatch(target) || validRecordCid(target))) {
      usageException('Use --to with a release ID or historical listing CID.');
    }
    if (expected != null && !validRecordCid(expected)) {
      usageException(
        'Use --expect-cid with the current listing CID (starts with bafyrei...) from devolve status or releases.',
      );
    }
    if (!options.flag('yes')) {
      throw const CliFailure(
        'confirmation_required',
        'Review the earlier release, then confirm rollback with --yes.',
      );
    }
    return withPublisher((session, repo) async {
      final current = await session.currentListing(repo, game);
      final currentCid = current?['cid'] as String?;
      if (current == null || currentCid == null) {
        throw const PublishingConflict(
          'This game has no live listing to roll back. Check devolve releases.',
        );
      }
      if (expected != null && currentCid != expected) {
        throw const PublishingConflict(
          'The listing changed or was withdrawn. Check devolve releases again.',
        );
      }
      final resolvedExpected = expected ?? currentCid;
      final listing = GameListing.fromRecord(object(current['value']));
      if (listing.build == null ||
          listing.playUrl !=
              gameUrl(session.context.gateway, 'g', repo.did, game)) {
        throw const PublishingConflict(
          'This game has no active build on the selected gateway.',
        );
      }
      final item = session.releases.find(repo.did, game, target);
      final ref = (uri: item.uri, cid: item.cid);
      if (listing.build == ref && listing.version == item.version) {
        throw const CliFailure(
          'invalid_input',
          'That release and version are already live.',
        );
      }
      final storage = await session.builds.forRead(
        item.target.did,
        repo,
        hostedPds: session.releases.hostedOrigin(
          repo.did,
          game,
          item,
          session.context.linkedPds,
        ),
      );
      // publishListing verifies the remote manifest, pinned CID, game URL
      // and worker readiness before issuing the conditional catalog write.
      final written = await session
          .publisher(repo, storage)
          .publishListing(
            GameListing(
              name: listing.name,
              playUrl: listing.playUrl,
              build: ref,
              version: item.version,
              updatedAt: DateTime.now().toUtc(),
            ),
            game: game,
            expectedCid: resolvedExpected,
            updatedFields: const {'build', 'version', 'updatedAt'},
          );
      final result = <String, dynamic>{
        'gameRkey': game,
        'uri': written.uri,
        'cid': written.cid,
        'release': item.target.key,
        'version': ?item.version,
        'ref': {'uri': item.uri, 'cid': item.cid},
        'playUrl': listing.playUrl.toString(),
        'previousCid': resolvedExpected,
      };
      session.recordPublication(repo, result);
      return result;
    });
  }
}
