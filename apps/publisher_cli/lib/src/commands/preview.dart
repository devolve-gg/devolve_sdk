import 'dart:io';

import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:devolve_publishing/release_content_type.dart';

import '../build_folder.dart';
import '../build_repositories.dart';
import '../capture_browser.dart';
import '../capture_store.dart';
import '../context.dart';
import '../failure.dart';
import '../listing_diff.dart';
import '../publisher_session.dart';
import 'command.dart';

String _shellArg(String value) {
  if (RegExp(r'^[A-Za-z0-9_./:@=-]+$').hasMatch(value)) return value;
  final escaped = value.replaceAll("'", Platform.isWindows ? "''" : r"'\''");
  return "'$escaped'";
}

final class PreviewCommand extends CliCommand {
  PreviewCommand(CliRuntime runtime)
    : super(
        runtime,
        'preview',
        'Create a public build and save an immutable local listing draft.\n'
            'Use the returned draftId to publish the reviewed listing.',
        argument: 'folder',
        optional: true,
      ) {
    addGameOption();
    addManualAuthorization();
    argParser
      ..addFlag(
        'list',
        negatable: false,
        help:
            'List saved drafts for this host and account. Optionally filter with --game ID.',
      )
      ..addFlag(
        'dry-run',
        negatable: false,
        help:
            'Validate locally and list file sizes and blob CIDs without signing in or uploading.',
      )
      ..addOption(
        'upload-bundle-to',
        valueHelp: 'PDS',
        help: 'Upload the entire bundle to this personal data server.',
      )
      ..addOption(
        'handle',
        valueHelp: 'ACCOUNT',
        help: 'Choose an account on the specified upload server.',
      )
      ..addFlag(
        'capture',
        negatable: false,
        help: 'Play in temporary Chrome and review local screenshots.',
      );
  }

  @override
  String get invocation =>
      'devolve preview [folder] [options]\n       devolve preview --list [--game ID]';

  @override
  Future<Json> execute() async {
    final selected = options.option('game');
    final game = selected == null ? null : gameId(selected);
    if (options.flag('list')) {
      if (options.rest.isNotEmpty ||
          [
            'capture',
            'dry-run',
            'upload-bundle-to',
            'handle',
            'no-browser',
          ].any(options.wasParsed)) {
        usageException(
          'Use preview --list with only --game and global options.',
        );
      }
      return withSession((session) async {
        final owner = await session.savedOwner();
        return {
          'did': owner,
          'drafts': session.drafts.list(
            owner,
            game: game,
            gateway: session.context.gateway,
          ),
        };
      });
    }
    final folder = options.rest.isNotEmpty
        ? options.rest.single
        : await defaultBuildFolder();
    if (folder == null) {
      usageException(
        'Supply a build folder (or run in a directory containing devolve.json or dist/devolve.json), or use --list.',
      );
    }
    if (options.wasParsed('handle') && !options.wasParsed('upload-bundle-to')) {
      usageException('Use --handle with --upload-bundle-to PDS.');
    }
    if (options.flag('capture')) {
      if (options.flag('dry-run')) {
        usageException('--capture requires a public preview. Omit --dry-run.');
      }
      if (options.flag('no-browser'))
        usageException('--capture needs a browser. Omit --no-browser.');
      io.requireInteraction(
        'Screenshot capture requires an interactive preview. Omit --capture.',
      );
    }
    if (options.flag('dry-run')) return _plan(folder, game);
    final result = await withPublisher(
      (session, repo) => _upload(session, repo, folder, game),
    );
    // Capture can take a minute. Release the session lock before opening Chrome.
    if (result['captureId'] != null) await _capture(result, await context);
    if (!io.json) {
      if (result['draftId'] case final String draftId) {
        final gameRkey = result['gameRkey'];
        final pinned = result['gamePinned'] == true;
        if (!pinned && gameRkey is String) {
          io.err.writeln(
            'Tip: pin this game across folders/machines by adding "game": "$gameRkey" to devolve.json.',
          );
        }
        final previewUrl = result['preview'];
        final nextCmd = pinned
            ? 'devolve publish --yes'
            : 'devolve publish $draftId --yes';
        if (previewUrl is String) {
          io.err.writeln('Preview: $previewUrl');
        }
        io.err.writeln(
          'Next: review the preview URL above, then run: $nextCmd',
        );
      }
    }
    return result;
  }

  Future<Json> _plan(String folder, String? game) async {
    final address = options.option('upload-bundle-to');
    final destination = address == null ? null : bundlePdsOrigin(address);
    final build = (await readBuild(folder)).build;
    if (build.largeFiles.isNotEmpty &&
        destination != null &&
        isBlueskyPds(destination)) {
      throw BlobLimitException(
        'The selected Bluesky PDS limits blobs to 50 MiB.',
        detail: buildReport(build),
      );
    }
    final plan = ReleaseUploadPlan(build);
    final startup = {
      build.entry,
      ...(build.startup?['critical'] as List? ?? const []).cast<String>(),
    };
    final sizes = <String, int>{};
    for (final file in build.files.entries) {
      final bytes = file.value;
      final type = releaseContentType(file.key).split(';').first;
      if (bytes.length >= 1024 &&
          (type.startsWith('text/') ||
              const {
                'application/wasm',
                'application/json',
                'application/manifest+json',
                'image/svg+xml',
                'model/gltf+json',
              }.contains(type))) {
        sizes[file.key] = await gzip.encoder
            .bind(Stream.value(bytes))
            .fold<int>(0, (n, chunk) => n + chunk.length);
      } else {
        sizes[file.key] = bytes.length;
      }
    }
    final initial = startup.fold<int>(0, (n, key) => n + sizes[key]!);
    final largest = sizes.keys.toList()
      ..sort((a, b) => sizes[b]!.compareTo(sizes[a]!));
    return {
      ...buildReport(build),
      'dryRun': true,
      'estimatedTransferBytes': sizes.values.fold<int>(0, (a, b) => a + b),
      'entryAndCriticalTransferBytes': initial,
      'largestTransfers': largest.take(5).toList(),
      if (initial > 2 * 1024 * 1024)
        'startupWarning':
            'Entry and critical downloads exceed 2 MiB. Consider loading large assets later.',
      'public': false,
      'gameRkey': ?game,
      'requestedPds': ?destination?.origin,
      'uniqueBlobs': plan.missing.length,
      'maxUploadBytes': plan.missing.values.fold<int>(
        0,
        (sum, path) => sum + build.files[path]!.length,
      ),
      'assets': [
        for (final file in build.files.entries)
          {
            'path': file.key,
            'bytes': file.value.length,
            'estimatedTransferBytes': sizes[file.key],
            'cid': plan.fileCids[file.key],
          },
      ],
      'estimate':
          'Before reuse of blobs from the previous build. Repository limits and hosted services are checked during preview.',
      if (build.listing?.name == null)
        'listingWarning': 'Add "name" to devolve.json before publishing.',
    };
  }

  Future<Json> _upload(
    PublisherSession session,
    ReleaseRepository repo,
    String folder,
    String? selected,
  ) async {
    final context = session.context;
    final selection = await readBuild(folder);
    final build = selection.build;
    final game =
        selected ??
        build.game ??
        session.projects.gameFor(repo.did, selection.root) ??
        tid();
    if (!isTid(game)) {
      String? handle;
      try {
        final profile = await HttpIdentityResolver(
          httpClient: client,
        ).resolve(repo.did).timeout(const Duration(seconds: 8));
        if (profile.handle != 'handle.invalid') handle = profile.handle;
      } on Exception {
        handle = null;
      }
      if (!handleOwnsGameKey(handle, game)) {
        final allowed = reverseDomainPrefix(handle);
        throw CliFailure(
          'forbidden',
          allowed == null
              ? 'Could not verify an AT Protocol handle for ${repo.did} to claim reverse-domain game ID "$game".'
              : 'Reverse-domain game ID "$game" does not match your verified handle (@$handle). Use "$allowed.<game>" or a 13-character TID.',
        );
      }
    }
    final current = await session.currentListing(repo, game);
    final liveValue = current?['value'] as Json?;
    if (!io.json && liveValue != null && build.listing != null) {
      final overwrites = listingOverwrites(build.listing!, liveValue);
      if (overwrites.isNotEmpty) {
        io.err.writeln(
          'Note: devolve.json differs from the live listing and publishing will overwrite:',
        );
        for (final change in overwrites) {
          io.err.writeln('  - ${change.summary}');
        }
      }
    }
    session.projects.remember(repo.did, selection.root, game);
    var pinned = build.game == game;
    if (build.game == null) {
      try {
        pinned = await writeManifestGameId(selection.root, game);
        if (pinned && !io.json) {
          io.err.writeln('Pinned "game": "$game" in devolve.json.');
        }
      } on FileSystemException {
        pinned = false;
      } on FormatException {
        pinned = false;
      }
    }
    final requested = options.option('upload-bundle-to');
    final suggestion = pdsLabel(context.suggestedPds);
    final retry = [
      'devolve',
      'preview',
      folder,
      if (this.config case final String config) ...['--config', config],
      '--game',
      game,
      '--upload-bundle-to',
      suggestion,
      if (options.flag('no-browser')) '--no-browser',
      if (options.flag('capture')) '--capture',
      if (io.json) '--json',
      if (io.nonInteractive) '--non-interactive',
    ].map(_shellArg).join(' ');
    Future<ReleaseRepository> choose(String address) {
      final target = bundlePdsOrigin(address);
      return session.builds.onPds(
        target,
        repo,
        linkedPds: context.linkedPds,
        account: options.option('handle'),
        askAccount: () {
          if (io.canPrompt) {
            final answer = io.prompt(
              'Account handle or DID on ${target.origin}: ',
            );
            if (answer != null && answer.isNotEmpty) return answer;
          }
          throw CliFailure.interaction(
            'Supply --upload-bundle-to ${pdsLabel(target)} --handle ACCOUNT to authorize an account on that PDS.',
          );
        },
      );
    }

    final initialDestination = requested == null
        ? repo
        : await choose(requested);
    io.err.writeln('Listing: ${repo.did} (${repo.pds})');
    final publishedBuild = (current?['value'] as Json?)?['build'] as Json?;
    final latestDraft = publishedBuild == null
        ? session.drafts.latest(repo.did, game)
        : null;
    Future<Json> upload(ReleaseRepository dest) {
      io.err.writeln('Bundle:  ${dest.did} (${dest.pds})');
      final priorBuild =
          publishedBuild ??
          (latestDraft != null &&
                  latestDraft.buildDid == dest.did &&
                  latestDraft.cid != null
              ? {
                  'uri': dest.uri(buildCollection, latestDraft.release),
                  'cid': latestDraft.cid,
                }
              : null);
      return session
          .publisher(repo)
          .preview(
            build,
            game,
            priorBuild,
            (note) {
              if (!io.json) io.err.writeln(note);
            },
            destination: dest,
            blobLimitGuidance:
                dest.did != repo.did ||
                    dest.pds.origin == context.suggestedPds.origin ||
                    requested != null
                ? 'Choose a PDS with a higher limit using --upload-bundle-to PDS.'
                : 'To use $suggestion, run: $retry',
          );
    }

    final (destination, draft) = await previewAtDestination(
      initialDestination,
      upload: upload,
      choose: choose,
      suggestedPds: context.suggestedPds,
      prompt: io.canPrompt && requested == null
          ? (message, defaultPds) {
              io.err.writeln(message);
              final hint = defaultPds == null ? '' : ' [$defaultPds]';
              return io.prompt('Upload the whole bundle to which PDS?$hint ');
            }
          : null,
    );
    final capture = options.flag('capture');
    final hasGallery =
        build.listing?.screenshots != null ||
        (current?['value']?['screenshots'] as List?)?.isNotEmpty == true;
    final captureId = capture && !hasGallery ? CaptureStore.newId() : null;
    final draftId = session.drafts.save(
      owner: repo.did,
      game: game,
      release: draft['release'] as String,
      cid: object(draft['ref'])['cid'] as String,
      previous: current?['cid'] as String?,
      buildDid: destination.did,
      hostedPds: destination.pds.origin == context.linkedPds?.origin
          ? destination.pds.origin
          : null,
      captureId: captureId,
      build: build,
    );
    return {
      ...Map<String, dynamic>.from(draft)..remove('game'),
      'gameRkey': game,
      'gamePinned': pinned,
      'draftId': draftId,
      if (build.listing != null) 'listing': build.listing!.report(),
      if (build.listing?.name == null)
        'listingWarning':
            'Add "name" to devolve.json and run preview again before publishing.',
      'public': true,
      'publisherDid': repo.did,
      'publisherPds': repo.pds.toString(),
      'buildDid': destination.did,
      'buildPds': destination.pds.toString(),
      if (captureId != null) 'captureId': captureId,
      if (capture && hasGallery)
        'captureWarning':
            'Skipped capture because the manifest or listing already declares screenshots.',
    };
  }

  Future<void> _capture(Json draft, Context context) async {
    final store = CaptureStore(context.home, draft['captureId'] as String);
    io.err.writeln('Release ${draft['release']} · ${draft['preview']}');
    io.err.writeln(
      'Play for 30 seconds or close the temporary Chrome window to finish. '
      'Screenshots stay local until you select them for publication.',
    );
    try {
      final shots = await capturePreview(Uri.parse(draft['preview'] as String));
      final command = [
        Platform.resolvedExecutable,
        if (Platform.script.path.endsWith('.dart'))
          Platform.script.toFilePath(),
        'publish',
        draft['draftId'] as String,
        '--game',
        draft['gameRkey'] as String,
        if (config case final String file) ...[
          '--config',
          File(file).absolute.path,
        ],
      ].map(_shellArg).join(' ');
      await store.save(shots, Platform.isWindows ? '& $command' : command);
      draft['review'] = store.review.path;
      draft['screenshotCount'] = shots.length;
      if (!io.json) await io.open(store.review.uri);
    } catch (error) {
      draft['captureWarning'] =
          'Preview saved. Screenshot capture failed. ${CliFailure.from(error).message}';
    }
  }
}
