import 'dart:io';

import 'package:devolve_publishing/devolve_publishing.dart';

import '../build_folder.dart';
import '../capture_store.dart';
import '../card_image.dart';
import '../failure.dart';
import '../listing_diff.dart';
import 'command.dart';

final class PublishCommand extends CliCommand {
  PublishCommand(CliRuntime runtime)
    : super(
        runtime,
        'publish',
        'Promote the reviewed draft to a public listing.\n'
            'Pass a build folder, omit the argument to use the current folder, or pass a specific draft ID.',
        argument: 'folder|draft-id',
        optional: true,
      ) {
    addGameOption();
    argParser
      ..addFlag(
        'yes',
        negatable: false,
        help: 'Confirm publication of the reviewed draft.',
      )
      ..addFlag(
        'overwrite-listing',
        negatable: false,
        help:
            'Confirm overwriting live listing metadata/images that differ from devolve.json.',
      )
      ..addOption(
        'screenshots',
        valueHelp: 'NUMBERS',
        help: 'Select preview screenshots in gallery order, e.g. 3,1.',
      )
      ..addOption(
        'capture-id',
        valueHelp: 'ID',
        help: 'Require the exact capture session from the picker.',
      );
  }

  @override
  Future<Json> execute() async {
    final selected = options.option('game');
    final game = selected == null ? null : gameId(selected);
    final raw = options.option('screenshots');
    if (raw == null && options.wasParsed('capture-id')) {
      usageException('Use --capture-id with --screenshots.');
    }
    final List<int>? numbers;
    try {
      numbers = raw == null ? null : screenshotNumbers(raw);
    } on PublishingException catch (error) {
      usageException(error.message);
    }
    if (!options.flag('yes') && !io.canPrompt) {
      throw const CliFailure(
        'confirmation_required',
        'Review the public preview, then confirm publication with --yes.',
      );
    }
    return withPublisher((session, repo) async {
      String? targetId = options.rest.firstOrNull;
      var targetGame = game;
      String? folderArg;
      if (targetId != null && await Directory(targetId).exists()) {
        folderArg = targetId;
        targetId = null;
      }
      if (targetId == null) {
        targetGame ??= await manifestGameId(folder: folderArg);
        if (targetGame == null) {
          final folder = folderArg ?? await defaultBuildFolder();
          if (folder != null) {
            final root = await Directory(folder).resolveSymbolicLinks();
            targetGame = session.projects.gameFor(repo.did, root);
          }
        }
        if (targetGame == null) {
          throw const CliFailure(
            'invalid_input',
            'Specify a draft ID, pass --game ID, or add "game": "<id>" to devolve.json.',
          );
        }
        final latest = session.drafts.latest(repo.did, targetGame);
        if (latest?.draftId == null) {
          throw CliFailure(
            'invalid_input',
            'No saved preview draft found for game $targetGame. Run devolve preview first.',
          );
        }
        targetId = latest!.draftId!;
      }
      final draft = await session.drafts.load(
        repo.did,
        targetId,
        game: targetGame,
        captureId: options.option('capture-id'),
      );
      final id = draft.captureId;
      final capture = id == null
          ? null
          : CaptureStore(session.context.home, id);
      if (numbers != null && capture == null) {
        throw const PublishingException(
          'This preview has no screenshots. Run preview --capture first.',
        );
      }
      final release = await session.forPreview(repo, draft.preview);
      final shots = numbers == null
          ? const <HubImage>[]
          : await capture!.read(
              numbers,
              expectedId: options.option('capture-id'),
            );
      final draftGame = draft.reference['game'] as String;
      final current = await session.currentListing(repo, draftGame);
      final liveValue = current?['value'] as Json?;
      final matchesPrevious = current?['cid'] == draft.reference['previous'];
      final overwrites = liveValue == null || !matchesPrevious
          ? const <ListingChange>[]
          : listingOverwrites(
              draft.listing,
              liveValue,
              capturedScreenshots: shots,
            );
      final name = draft.listing.name ?? liveValue?['name'] ?? draftGame;
      final label = '$name ($draftGame)';
      if (overwrites.isNotEmpty && !io.json) {
        io.err.writeln(
          'Warning: devolve.json differs from the live listing for $label and will overwrite:',
        );
        for (final change in overwrites) {
          io.err.writeln('  - ${change.summary}');
        }
      }
      final needsOverwriteConfirm =
          overwrites.isNotEmpty && !options.flag('overwrite-listing');
      if (needsOverwriteConfirm && !io.canPrompt) {
        final fields = overwrites.map((change) => change.field).join(', ');
        throw CliFailure(
          'confirmation_required',
          'Review listing changes ($fields), then pass --yes and --overwrite-listing.',
        );
      }
      if (io.canPrompt && (!options.flag('yes') || needsOverwriteConfirm)) {
        final question = needsOverwriteConfirm
            ? 'Publish $label and overwrite these live listing fields? [y/N] '
            : 'Publish $label to the public catalog? [y/N] ';
        final answer = io.prompt(question)?.toLowerCase();
        if (answer != 'y' && answer != 'yes') {
          throw CliFailure(
            'confirmation_required',
            needsOverwriteConfirm
                ? 'Publish cancelled. Remove fields from devolve.json to keep dashboard edits, or pass --overwrite-listing.'
                : 'Publish cancelled.',
          );
        }
      }
      final result = await release.promote(
        draft.reference,
        listing: draft.listing,
        capturedScreenshots: shots,
        cardImage: cardImage(
          draft.listing.icon ??
              (draft.listing.screenshots ?? shots).firstOrNull,
        ),
      );
      session.recordPublication(repo, result);
      if (capture != null) {
        try {
          await capture.discard();
        } on FileSystemException {
          io.err.writeln(
            'Published, but could not remove ${capture.directory.path}.',
          );
        }
      }
      if (overwrites.isNotEmpty) {
        result['overwrittenListingFields'] = [
          for (final change in overwrites) change.field,
        ];
      }
      if (!io.json) {
        if (result['playUrl'] case final String playUrl) {
          io.err.writeln('Published: $playUrl');
        }
      }
      return result;
    });
  }
}
