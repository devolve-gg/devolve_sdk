import 'dart:convert';
import 'dart:io';

import 'package:devolve_publisher_cli/src/context.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  late File config;
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('devolve-set-host-');
    addTearDown(() => dir.delete(recursive: true));
    config = File('${dir.path}/config.json');
  });

  MockClient discovery(String gateway, String publisher) =>
      MockClient((req) async {
        expect(req.url.path, '/.well-known/devolve-hosting');
        expect(req.headers.containsKey('authorization'), isFalse);
        return http.Response(
          jsonEncode({
            'service': 'devolve-game-cdn',
            'version': 1,
            'services': [],
            'origins': {'gateway': gateway, 'publisher': publisher},
          }),
          200,
        );
      });

  test(
    'a fresh installation and an explicit switch back use the official host',
    () async {
      final initial = (await Context.load(config.path))!;
      expect(initial.host.origin, 'https://api.devolve.gg');
      expect(initial.appview, initial.host);
      expect(initial.publisher.origin, 'https://devolve.gg');
      expect(initial.gateway.origin, 'https://cdn.devolve.gg');
      expect(initial.realtime.origin, 'https://realtime.devolve.gg');
      expect(initial.linkedPds?.origin, 'https://pds.devolve.gg');
      expect(await config.exists(), isFalse);

      await Context.setHost(
        'https://api.example.com',
        config.path,
        discovery('https://games.example.com', 'https://publisher.example.com'),
      );
      final restored = await Context.setHost(
        'https://api.devolve.gg/',
        config.path,
        MockClient((_) async => fail('The official host is built in.')),
      );
      expect(restored.name, initial.name);
      expect((await Context.load(config.path))!.host, initial.host);
    },
  );

  test(
    'active host survives restart, failed discovery, and switching back',
    () async {
      const first = 'https://api.example.com';
      const second = 'https://another.example.com';
      final service = discovery(
        'https://games.example.com',
        'https://portal.example.com',
      );
      final selected = await Context.setHost(first, config.path, service);
      expect((await Context.load(config.path))!.host.origin, first);
      expect(selected.appview.origin, 'https://portal.example.com');

      final other = await Context.setHost(second, config.path, service);
      expect(other.name, isNot(selected.name));
      await expectLater(
        Context.setHost(
          first,
          config.path,
          discovery('https://games.example.com', 'http://127.0.0.1'),
        ),
        throwsFormatException,
      );
      expect((await Context.load(config.path))!.host.origin, second);
      final restored = await Context.setHost('$first/', config.path, service);
      expect(restored.name, selected.name);
    },
  );

  test(
    'reuses matching local state from a previously named installation',
    () async {
      const gateway = 'https://games.example.com',
          publisher = 'https://publish.example.com';
      await config.writeAsString(
        jsonEncode({
          'contexts': {
            'studio': {'gateway': gateway, 'publisher': publisher},
          },
          'defaultContext': 'studio',
        }),
      );
      final before = (await Context.load(config.path))!;
      expect(before.name, 'studio');
      final after = await Context.setHost(
        gateway,
        config.path,
        discovery(gateway, publisher),
      );
      expect(after.name, before.name);
      final changed = await Context.setHost(
        gateway,
        config.path,
        discovery(gateway, 'https://different.example.com'),
      );
      expect(changed.name, isNot(before.name));
    },
  );
}
