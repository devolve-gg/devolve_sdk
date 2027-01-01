import 'dart:convert';
import 'dart:io';

import 'package:devolve_node/devolve_node.dart';
import 'package:devolve_node/src/node_environment.dart'
    show loadRuntimeEnvironment;
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late Map<String, dynamic> settings;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('appview-config-');
    settings = {
      'publicBaseUrl': 'https://appview.example.com',
      'allowedOrigins': ['https://games.example.com'],
      'dataDir': dir.path,
      'ident': {'pdsUrl': 'https://pds.example.com'},
    };
  });
  tearDown(() => dir.deleteSync(recursive: true));

  String mount(String name, String text) {
    final file = File('${dir.path}/$name');
    file.writeAsStringSync(text);
    return file.path;
  }

  final signingKey = 's' * 32;
  const password = ' password with spaces ';
  const keys = {'studio': 'example-api-key'};

  test('file settings and secrets produce the same config as inline JSON', () {
    final files = {
      'NODE_CONFIG_FILE': mount('appview.json', jsonEncode(settings)),
      'NODE_SECRET_FILE': mount('node-key', '$signingKey\n'),
      'PDS_ADMIN_PASSWORD_FILE': mount('password', '$password\r\n'),
      'NODE_API_KEYS_FILE': mount('api-keys', jsonEncode(keys)),
    };
    final config = loadNodeConfig(files);
    final legacy = loadNodeConfig({
      'NODE_CONFIG_JSON': jsonEncode({
        ...settings,
        'nodeSecret': signingKey,
        'ident': {...settings['ident'] as Map, 'serviceKey': password},
        'apiKeys': keys,
      }),
    });
    expect(config.nodeSecret, legacy.nodeSecret);
    expect(config.ident!.serviceKey, legacy.ident!.serviceKey);
    expect(config.apiKeys, legacy.apiKeys);
    expect(config.publicBaseUrl, legacy.publicBaseUrl);
    expect(config.dataDir, legacy.dataDir);
  });

  test('validates mixed input and rejects duplicate sources', () {
    final env = {
      'NODE_CONFIG_JSON': jsonEncode(settings),
      'NODE_SECRET_FILE': mount('node-key', 'short'),
    };
    expect(
      () => loadNodeConfig(env),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'validation',
          contains('32 characters'),
        ),
      ),
    );
    expect(
      () => loadNodeConfig({...env, 'NODE_CONFIG_FILE': 'missing'}),
      throwsFormatException,
    );
    settings['nodeSecret'] = signingKey;
    expect(
      () => loadNodeConfig({...env, 'NODE_CONFIG_JSON': jsonEncode(settings)}),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'source',
          contains('not both'),
        ),
      ),
    );
    expect(
      () => loadRuntimeEnvironment({
        'OAUTH_CLIENT_JWKS_JSON': '{}',
        'OAUTH_CLIENT_JWKS_FILE': 'missing',
      }),
      throwsFormatException,
    );
  });

  test(
    'missing, empty and malformed files fail without revealing their contents',
    () {
      for (final path in [
        '${dir.path}/missing',
        mount('empty', ' \n'),
        mount('malformed', '{"secret":"sensitive-marker"'),
        mount('wrong-type', '["sensitive-marker"]'),
      ]) {
        expect(
          () => loadNodeConfig({'NODE_CONFIG_FILE': path}),
          throwsA(
            isA<FormatException>()
                .having(
                  (e) => e.message,
                  'setting',
                  contains('NODE_CONFIG_FILE'),
                )
                .having(
                  (e) => e.toString(),
                  'redacted',
                  isNot(contains('sensitive-marker')),
                ),
          ),
        );
      }
      expect(
        () => loadNodeConfig({
          'NODE_CONFIG_JSON': jsonEncode(settings),
          'NODE_SECRET_FILE': '',
        }),
        throwsFormatException,
      );
    },
  );

  test(
    'file-based runtime inputs preserve existing key formats and aliases',
    () {
      const values = {
        'OAUTH_CLIENT_JWKS_JSON': '{"kty":"EC"}',
        'DEVOLVE_CREDENTIALS_KEY': 'base64-key',
        'PLAY_TICKET_SECRET': 'play-key',
        'WORKER_SESSION_KEY': 'legacy-key',
        'WORKER_INTERNAL_TOKENS': 'node1:first,node2:second',
        'WORKER_INTERNAL_TOKEN': 'worker-key',
        'CHALLENGE_SECRET_KEY': 'challenge-key',
      };
      final env = {
        for (final entry in values.entries)
          (entry.key == 'OAUTH_CLIENT_JWKS_JSON'
              ? 'OAUTH_CLIENT_JWKS_FILE'
              : '${entry.key}_FILE'): mount(
            entry.key,
            '${entry.value}\n',
          ),
        'UNRELATED_FILE': 'unused',
      };
      final result = loadRuntimeEnvironment(env);
      for (final entry in values.entries) {
        expect(result[entry.key], entry.value);
      }
      expect(loadRuntimeEnvironment(values), values);
    },
  );
}
