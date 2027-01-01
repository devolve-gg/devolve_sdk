// Only called by the ephemeral local PDS fixture. Never takes a remote URL.
import 'dart:convert';
import 'dart:io';
import 'package:devolve_animation/records.dart';
import 'package:devolve_core/devolve_core.dart';

void check(bool ok, String stage) {
  if (!ok) throw StateError(stage);
}

Future<void> main() async {
  final config = jsonDecode(stdin.readLineSync()!) as Json;
  final session = PlayerSession.withAccessToken(
    did: config['did'],
    pdsUrl: Uri.http('127.0.0.1:${config['port']}'),
    accessToken: config['token'],
  );
  final records = session.publicRecords('com.example.workshop.animation');
  final legacy = session.publicRecords('com.example.workshop.legacy');
  const slot = 'launch';
  final baseline =
      jsonDecode(
            File(
              'lib/src/spec/launch-strike.json',
            ).readAsStringSync(),
          )
          as Json;
  const flags = AnimationFeatures(
    editor: true,
    read: true,
    write: true,
    effects: true,
  );
  Future<AnimationSlot> open(AnimationFeatures features) => AnimationSlot.open(
    store: PublicAnimationStore(records),
    session: 'test',
    slot: slot,
    features: features,
    baseline: baseline,
    bindings: {
      'actor': AnimationBinding(start: [0, 0, 0], end: [0, 0, -2]),
    },
    effects: {'landing-dust'},
  );
  if (config['phase'] == 'write') {
    final old = await legacy.save(slot, {
      'motion': 'original',
    }, createOnly: true);
    final first = await open(flags), stale = await open(flags);
    check(first.source == AnimationSource.empty, 'empty slot');
    final draft = first.draft!;
    draft.request('patch', {
      'session': 'test',
      'slot': slot,
      'requestId': 'raise',
      'expectedRevision': 0,
      'operations': [
        {'op': 'setKeyValue', 'track': 'jump', 'key': 'j1', 'value': 1.5},
      ],
    });
    final v1 = await first.save(expectedRevision: 1, confirmed: true);
    check(!draft.dirty, 'acknowledgement');
    Future<void> conflict(AnimationSlot other) async {
      try {
        await other.save(expectedRevision: 0, confirmed: true);
        throw StateError('Stale save succeeded');
      } on PlayerRecordException catch (e) {
        check(
          e.code == 'InvalidSwap' || e.statusCode == 409,
          'conditional save failed with $e',
        );
      } finally {
        other.close();
      }
    }

    await conflict(stale);
    final reader = await open(flags);
    draft.edit([
      {'op': 'setKeyValue', 'track': 'jump', 'key': 'j1', 'value': 1.75},
    ]);
    final v2 = await first.save(expectedRevision: 2, confirmed: true);
    check(v2 != v1, 'new CID');
    await conflict(reader);
    first.close();
    stdout.writeln(jsonEncode({'current': v2, 'legacy': old}));
  } else {
    final old = await legacy.load(slot);
    check(
      old?.cid == config['legacy'] && old?.value['motion'] == 'original',
      'legacy record',
    );
    final off = await open(const AnimationFeatures(editor: true, write: true));
    check(
      !off.canSave && off.clip.sample(300)['actor']!.position[1] == 1.2,
      'fallback',
    );
    off.close();
    final read = await open(const AnimationFeatures(read: true));
    check(
      !read.canSave && read.clip.sample(300)['actor']!.position[1] == 1.75,
      'restored playback',
    );
    read.close();
    final restored = await open(flags);
    check(restored.canSave && !restored.draft!.dirty, 'writable after restore');
    check(
      (await records.load(slot))?.cid == config['current'],
      'intact v2 CID',
    );
    restored.close();
    stdout.writeln(
      'Real PDS restart, old and new CIDs, conflicts and playback passed',
    );
  }
}
