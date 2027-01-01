import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:http/http.dart' as http;
import 'hub_publisher.dart';
import 'release_http.dart';
import 'release_manifest.dart';
import 'release_repository.dart';

const ready = <String, dynamic>{'missing': <String>[], 'needsReferee': false};

Future<Json> hostServices(
  http.Client client,
  Uri gateway,
  List<String> requested,
) async {
  final result = (await readJson(
    client,
    gateway.resolve('/.well-known/devolve-hosting'),
  ))!;
  final offered = result['services'];
  final service = result['service'];
  if ((service != 'devolve-game-cdn' && service != 'devolve-game-gateway') ||
      offered is! List) {
    throw const PublishingException('Could not identify the Devolve gateway.');
  }
  final missing = requested.where((name) => !offered.contains(name));
  if (missing.isNotEmpty) {
    final advertised = offered.isEmpty ? 'none' : offered.join(', ');
    throw PublishingException(
      'The gateway (${gateway.origin}) does not offer ${missing.join(', ')}. '
      'Advertised at /.well-known/devolve-hosting: $advertised.',
    );
  }
  return result;
}

Future<Json> readiness(http.Client client, Uri preview, String cid) async {
  final result = (await readJson(client, preview.resolve('readiness.json')))!;
  if (result['release'] != cid ||
      result['missing'] is! List ||
      result['needsReferee'] is! bool) {
    throw const PublishingConflict(
      'The preview changed. Review this release again.',
    );
  }
  return result;
}

/// A preview uploads each distinct blob once and can reuse blobs verified
/// against a previous release on the same repository.
final class ReleaseUploadPlan {
  ReleaseUploadPlan(ReleaseBuild build, {Map<String, Json> prior = const {}}) {
    for (final file in build.files.entries) {
      final cid = fileCid(file.value);
      fileCids[file.key] = cid;
      if (!prior.containsKey(cid)) missing.putIfAbsent(cid, () => file.key);
    }
  }

  final fileCids = <String, String>{};
  final missing = <String, String>{};
}

class ReleasePublisher {
  ReleasePublisher(
    this.catalogRepo, {
    this.buildRepo,
    required this.gateway,
    required this.client,
  });
  final ReleaseRepository catalogRepo;
  final ReleaseRepository? buildRepo;
  final Uri gateway;
  final http.Client client;

  Uri previewUrl(String game, String key, {String? storageDid}) => gameUrl(
    gateway,
    'b',
    storageDid ?? catalogRepo.did,
    key,
  ).resolve('preview/$game/');

  Future<Map<String, Json>> _prior(
    ReleaseRepository repo,
    Json? reference,
  ) async {
    final prior = <String, Json>{};
    final target = parseBuildUri(reference?['uri']);
    if (target == null || target.did != repo.did) return prior;
    try {
      final row = await repo.read(buildCollection, target.key);
      if (row == null || row['cid'] != reference?['cid']) return prior;
      final manifest = object(row['value']);
      if (manifestKey(manifest) != target.key) return prior;
      for (final raw in manifest['files'] as List) {
        final blob = object(object(raw)['blob']);
        prior[blob['ref'][r'$link'] as String] = blob;
      }
    } catch (_) {
      // The previous release is optional for upload.
    }
    return prior;
  }

  Future<Json> preview(
    ReleaseBuild build,
    String game,
    Json? previousBuild,
    void Function(String) note, {
    ReleaseRepository? destination,
    String blobLimitGuidance = largeBlobGuidance,
  }) async {
    final largeFiles = build.largeFiles;
    final repo =
        destination ??
        (largeFiles.isEmpty ? catalogRepo : buildRepo ?? catalogRepo);
    if (largeFiles.isNotEmpty && isBlueskyPds(repo.pds)) {
      throw BlobLimitException(
        'Bluesky limits blobs to 50 MiB. Oversized files: '
        '${largeFiles.join(', ')}. $blobLimitGuidance',
        detail: build.report(),
      );
    }
    await hostServices(client, gateway, build.services);
    final prior = await _prior(repo, previousBuild);
    final plan = ReleaseUploadPlan(build, prior: prior);
    final fileCids = plan.fileCids;
    final missing = plan.missing;
    final totalUnique = fileCids.values.toSet().length;
    final reused = totalUnique - missing.length;
    if (missing.isEmpty && reused > 0) {
      note('All $reused file(s) unchanged; nothing to upload.');
    } else if (reused > 0) {
      note('Reusing $reused unchanged file(s), uploading ${missing.length}.');
    }
    final uploads = missing.entries.iterator;
    var failed = false;

    Future<void> uploadFiles() async {
      try {
        while (!failed && uploads.moveNext()) {
          final cid = uploads.current.key, name = uploads.current.value;
          final bytes = build.files[name]!;
          note('Uploading $name.');
          final Json blob;
          try {
            blob = await repo.upload(bytes, expectedCid: cid);
          } on HubException catch (error) {
            if (error.status != 413 && error.code != 'BlobTooLarge') rethrow;
            throw BlobLimitException(
              'The build PDS rejected $name because it exceeds its blob limit. '
              '$blobLimitGuidance',
              status: error.status,
              detail: build.report(),
            );
          }
          if (!validBlob(blob, cid: cid, size: bytes.length)) {
            throw PublishingException('Unexpected repository blob for $name.');
          }
          prior[cid] = blob;
        }
      } catch (_) {
        failed = true;
        rethrow;
      }
    }

    await Future.wait([
      for (var i = 0; i < 4 && i < missing.length; i++) uploadFiles(),
    ]);
    final manifest = <String, dynamic>{
      r'$type': buildCollection,
      'entry': build.entry,
      'startup': ?build.startup,
      'name': ?build.listing?.name,
      if (build.services.isNotEmpty) 'services': build.services,
      if (build.playerCollections.isNotEmpty)
        'playerCollections': build.playerCollections,
      if (build.agent != null) 'agent': build.agent,
      if (build.worker != null) 'worker': build.worker,
      if (build.physics != null) 'physics': build.physics,
      'files': [
        for (final file in fileCids.entries)
          {'path': file.key, 'blob': prior[file.value]!},
      ],
    };
    final key = manifestKey(manifest);
    final saved = await repo.saveBuild(key, manifest);
    if (saved['uri'] != repo.uri(buildCollection, key) ||
        !validRecordCid(saved['cid']) ||
        manifestKey(object(saved['value'])) != key) {
      throw const PublishingException(
        'The repository returned an unexpected build.',
      );
    }
    return _release(
      game,
      key,
      saved,
      worker: build.worker != null,
      softReadiness: true,
      url: previewUrl(game, key, storageDid: repo.did),
    );
  }

  Future<Json> describe(String game, String key, {String? storageDid}) async {
    final did = storageDid ?? catalogRepo.did;
    final repo = did == catalogRepo.did ? catalogRepo : buildRepo;
    if (repo == null || repo.did != did) {
      throw const PublishingException(
        'The selected release requires its original build repository.',
      );
    }
    final row = await repo.read(buildCollection, key);
    if (row == null || manifestKey(object(row['value'])) != key) {
      throw const PublishingException(
        'The publisher’s release is unavailable.',
      );
    }
    return _release(
      game,
      key,
      row,
      worker: object(row['value']).containsKey('worker'),
      url: previewUrl(game, key, storageDid: did),
    );
  }

  Future<Json> _release(
    String game,
    String key,
    Json row, {
    required bool worker,
    required Uri url,
    bool softReadiness = false,
  }) async {
    Json report = ready;
    if (worker ||
        softReadiness ||
        object(row['value']).containsKey('startup')) {
      try {
        report = await readiness(client, url, row['cid'] as String);
      } catch (error) {
        if (!softReadiness) rethrow;
        report = {'unavailable': message(error)};
      }
    }
    return {
      'game': game,
      'release': key,
      'preview': url.toString(),
      'playUrl': gameUrl(gateway, 'g', catalogRepo.did, game).toString(),
      'ref': {'uri': row['uri'], 'cid': row['cid']},
      'readiness': report,
    };
  }

  /// Checks that the owner, release and play link agree before writing the
  /// listing. The same readiness policy applies in the browser and terminal.
  Future<PublishedRecord> publishListing(
    GameListing listing, {
    required String game,
    String? expectedCid,
    Set<String>? updatedFields,
  }) async {
    final build = listing.build;
    if (build != null) {
      final target = parseBuildUri(build.uri);
      if (target == null) {
        throw const PublishingException('Invalid build reference.');
      }
      final release = await describe(game, target.key, storageDid: target.did);
      if (object(release['ref'])['cid'] != build.cid ||
          release['playUrl'] != listing.playUrl.toString()) {
        throw const PublishingConflict(
          'The release changed. Open the preview again.',
        );
      }
      _requireReadiness(release);
    }
    return _writeListing(
      listing,
      game: game,
      expectedCid: expectedCid,
      updatedFields: updatedFields,
    );
  }

  Future<PublishedRecord> _writeListing(
    GameListing listing, {
    required String game,
    String? expectedCid,
    bool createOnly = false,
    Set<String>? updatedFields,
  }) => catalogRepo.hub.publish(
    catalogRepo.credentials,
    listing,
    rkey: game,
    expectedCid: expectedCid,
    createOnly: createOnly,
    updatedFields: updatedFields,
  );

  void _requireReadiness(Json release) {
    final status = object(release['readiness']),
        missing = status['missing'] as List;
    final referee = status['needsReferee'] == true;
    if (missing.isNotEmpty || referee) {
      throw PublishingException(
        'Open the preview, sign in as publisher, and select Production under Worker credentials. '
                '${missing.isEmpty ? '' : 'Configure ${missing.join(', ')}. '}'
                '${referee ? 'Enable and approve the public match referee.' : ''}'
            .trimRight(),
        detail: release,
      );
    }
  }

  Future<Json> promote(
    Json draft, {
    ReleaseListingManifest? listing,
    List<HubImage> capturedScreenshots = const [],
    HubImage? cardImage,
  }) async {
    final game = draft['game'] as String;
    final release = await describe(
      game,
      draft['release'] as String,
      storageDid: draft['build_did'] as String?,
    );
    final ref = object(release['ref']);
    if (ref['cid'] != draft['cid']) {
      throw const PublishingConflict('The release changed. Run preview again.');
    }
    _requireReadiness(release);
    final current = await catalogRepo.read(catalogCollection, game);
    final value = current?['value'] as Json?;
    // Captures belong to the catalog owner, even for a separately hosted
    // release. Never let an optional gallery replace the developer's work.
    if (capturedScreenshots.isNotEmpty) {
      if (listing?.screenshots != null ||
          (current?['cid'] == draft['previous'] &&
              (value?['screenshots'] as List?)?.isNotEmpty == true)) {
        throw const PublishingException(
          'This game already declares screenshots. Publish without --screenshots.',
        );
      }
      if (capturedScreenshots.length > maxScreenshots ||
          capturedScreenshots.any(
            (shot) =>
                shot.bytes.isEmpty ||
                shot.bytes.length > maxScreenshotBytes ||
                !catalogImageTypes.contains(shot.mimeType),
          )) {
        throw const PublishingException('Invalid captured screenshots.');
      }
    }
    final title = listing?.name ?? value?['name'];
    final subtitle = listing?.tagline ?? value?['tagline'] ?? '';
    if (title is! String ||
        title.isEmpty ||
        utf8.encode(title).length > 64 ||
        subtitle is! String ||
        utf8.encode(subtitle).length > 160) {
      throw const PublishingException(
        'Declare "name" (up to 64 characters) in devolve.json before publishing.',
      );
    }
    final updateArt =
        listing?.icon != null ||
        (value?['icon'] == null &&
            (listing?.screenshots != null || capturedScreenshots.isNotEmpty));
    final intended = GameListing(
      cardImage: updateArt ? cardImage : null,
      name: title,
      tagline: subtitle,
      description: listing?.description ?? '',
      playUrl: Uri.parse(release['playUrl'] as String),
      icon: listing?.icon,
      screenshots: listing?.screenshots ?? capturedScreenshots,
      tags: listing?.tags ?? const [],
      players: listing?.players,
      version: listing?.version,
      build: (uri: ref['uri'] as String, cid: ref['cid'] as String),
      updatedAt: DateTime.now().toUtc(),
    );
    final fields = {
      'name',
      'playUrl',
      'build',
      'updatedAt',
      if (listing?.tagline != null || current == null) 'tagline',
      if (listing?.description != null) 'description',
      if (listing?.icon != null) 'icon',
      if (updateArt) 'cardImage',
      if (listing?.screenshots != null || capturedScreenshots.isNotEmpty)
        'screenshots',
      if (listing?.tags != null) 'tags',
      if (listing?.players != null) 'players',
      if (listing?.version != null) 'version',
    };
    if (current?['cid'] != draft['previous']) {
      // A previous write may have succeeded even though its reply was lost.
      // Only acknowledge it if every requested edit, including image order,
      // already matches. Never issue another write against a changed CID.
      Json descriptor(HubImage image) => image.descriptor(fileCid(image.bytes));
      final expected = intended.toRecord(
        cardImage: intended.cardImage == null
            ? null
            : descriptor(intended.cardImage!),
        icon: intended.icon == null ? null : descriptor(intended.icon!),
        screenshots: intended.screenshots.map(descriptor).toList(),
      );
      if (current != null &&
          value != null &&
          fields.every(
            (field) =>
                field == 'updatedAt' ||
                (expected.containsKey(field) == value.containsKey(field) &&
                    const DeepCollectionEquality().equals(
                      expected[field],
                      value[field],
                    )),
          )) {
        return {
          'uri': current['uri'],
          'cid': current['cid'],
          'version': ?value['version'],
          ...release,
        };
      }
      throw const PublishingConflict(
        'The listing changed after preview. Run preview again against this game ID.',
      );
    }
    final written = await _writeListing(
      intended,
      game: game,
      expectedCid: current?['cid'] as String?,
      createOnly: current == null,
      updatedFields: fields,
    );
    return {
      'uri': written.uri,
      'cid': written.cid,
      'version': ?(listing?.version ?? value?['version']),
      ...release,
    };
  }

  Future<Json> unpublish(String game, String? cid) async {
    final current = await catalogRepo.read(catalogCollection, game);
    if (current == null) return {'game': game, 'unpublished': true};
    if (cid != null && current['cid'] != cid) {
      throw const PublishingConflict(
        'The listing changed. Check status before unpublishing.',
      );
    }
    await catalogRepo.hub.unpublish(
      catalogRepo.credentials,
      game,
      expectedCid: current['cid'] as String,
    );
    return {
      'game': game,
      'unpublished': true,
      'uri': current['uri'],
      'build': object(current['value'])['build'],
      'detail':
          'The directory listing is removed. The release and independent repository records can remain public.',
    };
  }
}
