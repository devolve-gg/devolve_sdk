import 'dart:convert';
import 'dart:typed_data';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:test/test.dart';

void main() {
  group('game keys and handle ownership', () {
    test('isReverseDomainGameKey accepts valid keys and rejects malformed ones', () {
      for (final valid in [
        'gg.devolve.neocycle',
        'com.example.studio.my-game-2',
        'io.github.user1.a',
        'a.b.c',
      ]) {
        expect(isReverseDomainGameKey(valid), isTrue, reason: valid);
        expect(isGameKey(valid), isTrue, reason: valid);
      }

      for (final invalid in [
        '',
        'gg.devolve', // only 2 segments
        'GG.devolve.game', // uppercase
        'gg.devolve.game-', // trailing hyphen
        'gg.-devolve.game', // leading hyphen
        'gg..devolve.game', // empty segment
        'a....', // dots only
        '1com.example.game', // starts with digit
        'gg.devolve.my_game', // underscore
        'gg.devolve.${'a' * 120}', // > 128 chars
      ]) {
        expect(isReverseDomainGameKey(invalid), isFalse, reason: invalid);
      }
    });

    test('reverseDomainPrefix normalizes handles and rejects invalid ones', () {
      expect(reverseDomainPrefix('devolve.gg'), 'gg.devolve');
      expect(reverseDomainPrefix('@Devolve.GG.'), 'gg.devolve');
      expect(reverseDomainPrefix('alice.devolve.gg'), 'gg.devolve.alice');
      expect(reverseDomainPrefix('studio.example.com'), 'com.example.studio');

      for (final invalid in [
        null,
        '',
        'localhost',
        'devolve..gg',
        '-bad.devolve.gg',
        'bad-.devolve.gg',
        'has space.gg',
      ]) {
        expect(reverseDomainPrefix(invalid), isNull, reason: '$invalid');
      }
    });

    test('handleOwnsGameKey enforces verified handle namespace', () {
      // TIDs are always allowed.
      expect(handleOwnsGameKey(null, 'aldlkjnyx64lc'), isTrue);
      expect(handleOwnsGameKey('other.gg', 'aldlkjnyx64lc'), isTrue);

      // Matching handle owns keys strictly beneath its reversed prefix.
      expect(handleOwnsGameKey('devolve.gg', 'gg.devolve.neocycle'), isTrue);
      expect(handleOwnsGameKey('@devolve.gg', 'gg.devolve.sub.game'), isTrue);
      expect(
        handleOwnsGameKey('alice.devolve.gg', 'gg.devolve.alice.chess'),
        isTrue,
      );

      // Prefix spoofing, sibling domains, parent claiming, or missing handle fail.
      expect(handleOwnsGameKey(null, 'gg.devolve.neocycle'), isFalse);
      expect(
        handleOwnsGameKey('devolve.gg', 'gg.devolve2.neocycle'),
        isFalse,
      );
      expect(
        handleOwnsGameKey('alice.devolve.gg', 'gg.devolve.neocycle'),
        isFalse,
      );
      expect(
        handleOwnsGameKey('other.example', 'gg.devolve.neocycle'),
        isFalse,
      );
      expect(handleOwnsGameKey('devolve.gg', 'gg.devolve'), isFalse);
    });
  });

  group('manifest game field and worker error diagnostics', () {
    Future<ReleaseBuild> inspect(Map<String, Object?> manifest) {
      final configBytes = Uint8List.fromList(utf8.encode(jsonEncode(manifest)));
      final htmlBytes = Uint8List.fromList(utf8.encode('<!doctype html>'));
      return inspectRelease([
        ReleaseFile('devolve.json', configBytes.length, () async => configBytes),
        ReleaseFile('index.html', htmlBytes.length, () async => htmlBytes),
      ]);
    }

    test('accepts TID or reverse-domain game in devolve.json', () async {
      final tidBuild = await inspect({
        'format': 1,
        'game': 'aldlkjnyx64lc',
        'name': 'Lunar',
      });
      expect(tidBuild.game, 'aldlkjnyx64lc');
      expect(tidBuild.report()['game'], 'aldlkjnyx64lc');

      final rdnsBuild = await inspect({
        'format': 1,
        'game': 'gg.devolve.neocycle',
        'name': 'Neocycle',
      });
      expect(rdnsBuild.game, 'gg.devolve.neocycle');

      await expectLater(
        inspect({'format': 1, 'game': 'not-a-valid-key', 'name': 'Bad'}),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('game in devolve.json'),
          ),
        ),
      );
    });

    test('workerDescriptor reports specific actionable error messages', () {
      expect(
        () => workerDescriptor({
          'module': 'arena.wasm',
          'abi': 1,
          'operations': <String, dynamic>{},
          'room': {'callers': ['player'], 'tickHz': 60, 'capacity': 4},
        }),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('Rename "room" to "world"'),
          ),
        ),
      );

      expect(
        () => workerDescriptor({
          'module': 'arena.wasm',
          'abi': 1,
          'operations': <String, dynamic>{},
          'world': {'callers': ['player'], 'tickHz': 120, 'capacity': 4},
        }),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('worker.world.tickHz'),
          ),
        ),
      );

      expect(
        () => workerDescriptor({
          'module': 'arena.wasm',
          'abi': 1,
          'operations': <String, dynamic>{},
          'world': {'callers': ['player'], 'tickHz': 60, 'capacity': 0},
        }),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('worker.world.capacity'),
          ),
        ),
      );
    });
  });
}
