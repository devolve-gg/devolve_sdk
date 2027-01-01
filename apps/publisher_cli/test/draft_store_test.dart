import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_publisher_cli/src/build_folder.dart';
import 'package:devolve_publisher_cli/src/context.dart';
import 'package:devolve_publisher_cli/src/failure.dart';
import 'package:devolve_publisher_cli/src/storage/cli_state.dart';
import 'package:devolve_publisher_cli/src/storage/draft_store.dart';
import 'package:devolve_publisher_cli/src/storage/migrations.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:test/test.dart';

void main() {
  const owner = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
  const storage = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
  const game = 'al5sejmco4lf3';
  const release = '1234567890abcdef1234567890abcdef';
  const uri = 'at://$storage/$buildCollection/$release';
  late Directory dir;
  late Context context;
  late CliState state;
  late DraftStore store;

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('draft-store-');
    addTearDown(() => root.delete(recursive: true));
    dir = await root.createTemp('game-');
    context = Context('test', root.path, {
      'gateway': Uri.https('games.example.com'),
      'publisher': Uri.https('publisher.example.com'),
    });
    state = await CliState.open(context);
    addTearDown(() => state.close());
    store = DraftStore(state.db);
    await File.fromUri(
      dir.uri.resolve('index.html'),
    ).writeAsString('<p>Game</p>');
    await File.fromUri(dir.uri.resolve('image.png')).writeAsBytes([1, 2, 3]);
  });

  Future<String> save(String name, {String? previous}) async {
    await File.fromUri(dir.uri.resolve('devolve.json')).writeAsString(
      jsonEncode({
        'format': 1,
        'name': name,
        'description': 'First game',
        'tags': ['puzzle'],
        'players': {'min': 1, 'max': 2},
        'version': '1.0',
        'icon': 'image.png',
        'screenshots': ['image.png'],
      }),
    );
    return store.save(
      owner: owner,
      game: game,
      release: release,
      cid: 'bafyrei${'a' * 52}',
      previous: previous,
      buildDid: storage,
      hostedPds: 'https://storage.example.com',
      captureId: null,
      build: (await readBuild(dir.path)).build,
    );
  }

  final rejected = throwsA(isA<PublishingException>());

  test('preview list is newest first and scoped to owner and game', () async {
    final a = await save('A');
    final b = await save('B');
    final drafts = store.list(owner, gateway: context.gateway, game: game);
    expect(drafts.map((row) => row['draftId']), [b, a]);
    expect(drafts.first['name'], 'B');
    expect(drafts.first['version'], '1.0');
    expect(drafts.first['preview'], endsWith('/$release/preview/$game/'));
    expect(drafts.first.containsKey('snapshot'), false);
    expect(store.list(storage, gateway: context.gateway), isEmpty);
    expect(store.list(owner, gateway: context.gateway, game: 'other'), isEmpty);
    state.db.execute("UPDATE previews SET game='changed'");
    expect(() => store.list(owner, gateway: context.gateway), rejected);
  });

  test(
    'upgrading keeps previews separate from confirmed publications',
    () async {
      final id = await save('Not yet published');
      state.db.execute('DROP TABLE publications; PRAGMA user_version=4;');
      migrate(state.db);
      expect(state.releases.history(owner, game, null), isEmpty);
      expect((await store.load(owner, id)).preview.draftId, id);
      expect(
        () => state.releases.find(owner, game, release),
        throwsA(isA<CliFailure>()),
      );
    },
  );

  test('history binds the owner, game, storage, version and both CIDs', () {
    final first = 'bafyrei${'a' * 52}';
    final second = 'bafyrei${'b' * 52}';
    final ref = {'uri': uri, 'cid': 'bafyrei${'c' * 52}'};
    final history = state.releases;
    history.remember(owner, game, first, ref, 'v1');
    history.remember(owner, game, first, ref, 'v1');
    expect(history.history(owner, game, first), hasLength(1));
    expect(history.find(owner, game, release).target.did, storage);
    expect(history.history(storage, game, first), isEmpty);
    expect(history.history(owner, 'other', first), isEmpty);
    history.remember(owner, game, second, ref, 'v2');
    expect(
      () => history.find(owner, game, release),
      throwsA(isA<CliFailure>()),
    );
    expect(history.find(owner, game, first).version, 'v1');
    expect(history.history(owner, game, first).first.listingCid, first);
    state.db.execute("UPDATE publications SET version='other'");
    expect(() => history.find(owner, game, first), throwsA(isA<CliFailure>()));
  });

  test(
    'an overlapping command reports busy and leaves the first session usable',
    () async {
      await expectLater(
        CliState.open(context),
        throwsA(
          isA<CliFailure>().having((error) => error.code, 'code', 'busy'),
        ),
      );
      state.projects.remember(owner, dir.path, game);
      expect(state.projects.gameFor(owner, dir.path), game);
      expect(state.projects.gameFor(storage, dir.path), isNull);
    },
  );

  test('a newer database is left untouched', () {
    final version = state.db.userVersion + 1;
    state.db.userVersion = version;
    expect(() => migrate(state.db), throwsStateError);
    expect(state.db.userVersion, version);
  });

  test('a draft survives rebuild, folder removal and CLI restart', () async {
    final first = await save('Game A');
    expect(await save('Game A'), first);
    expect((await store.load(owner, uri, game: game)).listing.name, 'Game A');
    final second = await save('Game B');
    expect(second, isNot(first));
    expect(await save('Game B', previous: 'new-cid'), isNot(second));
    expect(state.db.select('SELECT cid FROM preview_assets'), hasLength(1));
    await dir.delete(recursive: true);
    state.close();
    state = await CliState.open(context);
    store = DraftStore(state.db);
    final draft = await store.load(owner, first);
    expect(draft.preview.buildDid, storage);
    expect(draft.preview.draftId, first);
    expect(draft.reference['previous'], isNull);
    expect(draft.reference, isNot(contains('snapshot')));
    expect(draft.listing.name, 'Game A');
    expect(draft.listing.players, (min: 1, max: 2));
    expect(draft.listing.icon!.bytes, [1, 2, 3]);
    expect(draft.listing.screenshots!.single.bytes, [1, 2, 3]);
    expect((await store.load(owner, second)).listing.name, 'Game B');
    await expectLater(store.load(owner, release), rejected);
    await expectLater(store.load(owner, uri, game: game), rejected);
    await expectLater(store.load(storage, first), rejected);
    await expectLater(store.load(owner, first, game: 'wrong'), rejected);
    await expectLater(store.load(owner, first, captureId: 'other'), rejected);
  });

  test(
    'rejects changed metadata, missing images and different bytes',
    () async {
      final id = await save('Game A');
      state.db.execute('UPDATE preview_assets SET bytes=?', [
        Uint8List.fromList([3, 2, 1]),
      ]);
      await expectLater(store.load(owner, id), rejected);
      expect(await save('Game A'), id);
      expect((await store.load(owner, id)).listing.icon!.bytes, [1, 2, 3]);
      state.db.execute('DELETE FROM preview_assets');
      await expectLater(store.load(owner, id), rejected);
      await save('Game A');
      state.db.execute("UPDATE previews SET previous='modified'");
      await expectLater(store.load(owner, id), rejected);
    },
  );

  test(
    'legacy paths are retained for status and never reread for publication',
    () async {
      state.db.execute(
        'INSERT INTO previews(owner,game,release,cid,build_did,folder) VALUES(?,?,?,?,?,?)',
        [owner, game, release, 'old-cid', storage, dir.path],
      );
      await expectLater(store.load(owner, uri), rejected);
      await save('New preview');
      expect((await store.load(owner, uri)).listing.name, 'New preview');
    },
  );
}
