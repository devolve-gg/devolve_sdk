import 'dart:convert';

import 'package:devolve_node/devolve_node.dart';
import 'package:test/test.dart';

Map<String, dynamic> validConfig() => {
      'publicBaseUrl': 'https://worlds.example.com',
      'nodeSecret': 's3cret-node-secret-at-least-32-chars!!',
      'apiKeys': {'default': 'sk_test_key_1'},
      'dataDir': '/tmp/devolve-server-test',
      'listen': {'port': 8787, 'address': '127.0.0.1'},
      'allowedOrigins': ['https://game.example.com'],
      'limits': {
        'maxWorlds': 10,
        'maxReservedCapacity': 200,
        'idleTtlSeconds': 60,
        'connectionsPerIpPerMinute': 30,
      },
      'joinTokenTtlSeconds': 600,
      'physics': true,
    };

Map<String, dynamic> withAuth(Map<String, dynamic> base,
        Map<String, dynamic> auth) =>
    {...base, 'auth': auth};

/// First problem NodeConfig.fromJson reports for [config], or null.
Object? configProblem(Map<String, dynamic> config) {
  try {
    NodeConfig.fromJson(config);
    return null;
  } on FormatException catch (e) {
    return e.message.split('\\n').first;
  }
}

void main() {
  test('auth defaults to the guest provider only', () {
    final config = NodeConfig.fromJson(validConfig());
    expect(config.auth.providers, ['guest']);
    expect(config.auth.atprotoEnabled, isFalse);
  });

  test('the atproto provider config parses', () {
    final config = NodeConfig.fromJson(withAuth(validConfig(), {
      'providers': ['guest', 'atproto'],
      'atproto': {
        'clientName': 'example worlds',
        'entrywayUrl': 'https://bsky.social',
        'plcDirectoryUrl': 'https://plc.directory',
      },
    }));
    expect(config.auth.providers, ['guest', 'atproto']);
    expect(config.auth.atprotoEnabled, isTrue);
    expect(config.auth.atproto!.clientName, 'example worlds');
    expect(config.auth.atproto!.entrywayUrl, 'https://bsky.social');
  });

  test('atproto without its settings is rejected', () {
    expect(
      () => NodeConfig.fromJson(withAuth(validConfig(), {
        'providers': ['atproto'],
      })),
      throwsFormatException,
    );
    expect(
      () => NodeConfig.fromJson(withAuth(validConfig(), {
        'providers': ['guest'],
        'atproto': {'clientName': 'x'},
      })),
      throwsFormatException,
    );
    expect(
      () => NodeConfig.fromJson(withAuth(validConfig(), {
        'providers': ['nosuch'],
      })),
      throwsFormatException,
    );
    expect(
      () => NodeConfig.fromJson(withAuth(validConfig(), {
        'providers': [],
      })),
      throwsFormatException,
    );
  });

  test('the example config parses with every field applied', () {
    final config = NodeConfig.fromJson(validConfig());
    expect(config.listen.port, 8787);
    expect(config.listen.address, '127.0.0.1');
    expect(config.publicBaseUrl, 'https://worlds.example.com');
    expect(config.apiKeys, {'default': 'sk_test_key_1'});
    expect(config.dataDir, '/tmp/devolve-server-test');
    expect(config.allowedOrigins, ['https://game.example.com']);
    expect(config.limits.maxWorlds, 10);
    expect(config.limits.idleTtlSeconds, 60);
    expect(config.joinTokenTtlSeconds, 600);
    expect(config.physics, isTrue);
  });

  test('adminDids defaults to empty (operator access disabled) and parses DIDs', () {
    final config = NodeConfig.fromJson(validConfig());
    expect(config.adminDids, isEmpty);
    final withAdmins = NodeConfig.fromJson({
      ...validConfig(),
      'adminDids': ['did:plc:admin1', 'did:web:op.example.com'],
    });
    expect(withAdmins.adminDids,
        ['did:plc:admin1', 'did:web:op.example.com']);
    // Not DIDs:
    expect(
        configProblem({
          ...validConfig(),
          'adminDids': ['admin.bsky.social'],
        }),
        contains('adminDids must be a list of DIDs'));
    expect(
        configProblem({
          ...validConfig(),
          'adminDids': 'did:plc:admin1',
        }),
        contains('adminDids must be a list of DIDs'));
    expect(
        configProblem({
          ...validConfig(),
          'adminDids': [123],
          'allowedOrigins': [456],
        }),
        contains('allowedOrigins must be a list of strings'));
    final withProxies = NodeConfig.fromJson({
      ...validConfig(),
      'trustedProxies': ['127.0.0.1', '172.18.0.2'],
    });
    expect(withProxies.trustedProxies, ['127.0.0.1', '172.18.0.2']);
  });

  test('defaults apply when optional sections are absent', () {
    final config =
        NodeConfig.fromJson(jsonDecode(jsonEncode({
              ...validConfig()
                ..['publicBaseUrl'] = 'http://127.0.0.1:8787'
                ..remove('listen')
                ..remove('limits')
                ..remove('allowedOrigins')
                ..remove('joinTokenTtlSeconds')
                ..remove('physics'),
            })));
    expect(config.listen.port, 8787);
    expect(config.listen.address, '0.0.0.0');
    expect(config.allowedOrigins, isEmpty);
    expect(config.limits.maxWorlds, 256);
    expect(config.limits.idleTtlSeconds, 300);
    expect(config.limits.connectionsPerIpPerMinute, 60);
    expect(config.joinTokenTtlSeconds, 900);
    expect(config.physics, isTrue);
  });

  test('missing or invalid fields fail fast, all problems at once', () {
    final broken = validConfig()
      ..remove('publicBaseUrl')
      ..remove('nodeSecret')
      ..remove('apiKeys')
      ..remove('dataDir')
      ..['nodeSecret'] = 'short'
      ..['extra'] = true;
    broken['limits'] = {'maxWorlds': 0, 'idleTtlSeconds': 999999999};
    Object? problem;
    try {
      NodeConfig.fromJson(broken);
    } on FormatException catch (e) {
      problem = e;
    }
    final message = (problem as FormatException).message;
    for (final expected in [
      'publicBaseUrl is required',
      'dataDir is required',
      'nodeSecret must be at least 16 characters',
      'Unknown config field: extra',
      'maxWorlds must be an integer in 1-100000',
      'idleTtlSeconds must be an integer in 1-86400',
    ]) {
      expect(message, contains(expected));
    }
  });

  test('bad publicBaseUrl and joinTokenTtlSeconds are rejected', () {
    Object? problemFor(Map<String, dynamic> config) {
      try {
        NodeConfig.fromJson(config);
        return null;
      } on FormatException catch (e) {
        return e.message;
      }
    }

    expect(
      problemFor({...validConfig(), 'publicBaseUrl': 'worlds.example.com'}),
      contains('publicBaseUrl must start with https://'),
    );
    expect(
      problemFor({...validConfig(), 'joinTokenTtlSeconds': 30}),
      contains('joinTokenTtlSeconds must be an integer in 60-86400'),
    );
    expect(
      problemFor({
        ...validConfig(),
        'listen': {'port': 80}
      }),
      contains('listen.port must be an integer in 1024-65535'),
    );
  });

  group('publishEvents', () {
    test('absent by default: disabled, nothing asked, nothing published',
        () {
      final config = NodeConfig.fromJson(validConfig());
      expect(config.publishEvents.enabled, isFalse);
      expect(config.publishEvents.gameId, isEmpty);
      expect(config.publishEvents.maxEventsPerMatch, 4);
      expect(config.publishEvents.summaryOnly, isTrue);
    });

    test('parses when enabled and requires a reverse-domain gameId', () {
      final config = NodeConfig.fromJson({
        ...validConfig(),
        'publishEvents': {
          'enabled': true,
          'gameId': 'com.example.golf',
          'maxEventsPerMatch': 2,
          'summaryOnly': false,
        },
      });
      expect(config.publishEvents.enabled, isTrue);
      expect(config.publishEvents.gameId, 'com.example.golf');
      expect(config.publishEvents.maxEventsPerMatch, 2);
      expect(config.publishEvents.summaryOnly, isFalse);

      expect(
        configProblem({
          ...validConfig(),
          'publishEvents': {'enabled': true},
        }),
        contains('publishEvents.gameId is required'),
      );
      expect(
        configProblem({
          ...validConfig(),
          'publishEvents': {'enabled': true, 'gameId': 'not a domain'},
        }),
        contains('publishEvents.gameId must be a reverse-domain id'),
      );
      expect(
        configProblem({
          ...validConfig(),
          'publishEvents': {'enabled': true, 'gameId': 'com.example.golf',
            'maxEventsPerMatch': 500},
        }),
        contains('maxEventsPerMatch must be an integer in 1-50'),
      );
    });

    test('unknown fields are rejected like everywhere else', () {
      expect(
        configProblem({
          ...validConfig(),
          'publishEvents': {'enabled': false, 'wat': 1},
        }),
        contains('Unknown publishEvents field: wat'),
      );
    });
  });

  group('hub (games hub)', () {
    test('absent by default: the hub is off', () {
      final config = NodeConfig.fromJson(validConfig());
      expect(config.hub, isNull);
    });

    test('an empty block consumes the ident PDS firehose; an explicit URL wins', () {
      final config = NodeConfig.fromJson({
        ...validConfig(),
        'ident': {'pdsUrl': 'http://localhost:2583'},
        'hub': {},
      });
      expect(config.hub!.firehoseUrl,
          'ws://localhost:2583/xrpc/com.atproto.sync.subscribeRepos');
      expect(config.hub!.docsUrl, isNull);
      expect(
        firehoseEndpoint(Uri.parse('https://pds.example.com/')).toString(),
        'wss://pds.example.com/xrpc/com.atproto.sync.subscribeRepos',
      );
      final explicit = NodeConfig.fromJson({
        ...validConfig(),
        'hub': {
          'firehoseUrl':
              'wss://relay.example.com/xrpc/com.atproto.sync.subscribeRepos',
          'docsUrl': 'https://docs.example.com/games-hub/',
        },
      });
      expect(explicit.hub!.firehoseUrl,
          'wss://relay.example.com/xrpc/com.atproto.sync.subscribeRepos');
      expect(explicit.hub!.docsUrl, 'https://docs.example.com/games-hub/');
    });

    test('without ident, a hub block needs a firehose URL', () {
      expect(
        configProblem({...validConfig(), 'hub': {}}),
        contains('hub.firehoseUrl'),
      );
      expect(
        configProblem({
          ...validConfig(),
          'hub': {'firehoseUrl': 'wss://relay.example.com/xrpc/other'},
        }),
        contains('hub.firehoseUrl'),
      );
      expect(
        configProblem({
          ...validConfig(),
          'hub': {'firehoseUrl': 'ftp://relay.example.com'},
        }),
        contains('hub.firehoseUrl'),
      );
      expect(
        configProblem({
          ...validConfig(),
          'hub': {'docsUrl': 3},
        }),
        contains('hub.docsUrl'),
      );
    });

    test('jetstreamUrl and announcer block parse and validate', () {
      final config = NodeConfig.fromJson({
        ...validConfig(),
        'ident': {'pdsUrl': 'https://pds.example.com'},
        'hub': {
          'jetstreamUrl': 'wss://jetstream2.us-east.bsky.network/subscribe',
          'jetstreamRewindSeconds': 3600,
          'announcer': {
            'identifier': 'official.example.com',
            'siteUrl': 'https://games.example.com',
            'graceSeconds': 45,
          },
        },
      });
      expect(
        config.hub!.jetstreamUrl,
        'wss://jetstream2.us-east.bsky.network/subscribe',
      );
      expect(config.hub!.jetstreamRewindSeconds, 3600);
      final announcer = config.hub!.announcer!;
      expect(announcer.pdsUrl, 'https://pds.example.com');
      expect(announcer.identifier, 'official.example.com');
      expect(announcer.siteUrl, 'https://games.example.com');
      expect(announcer.graceSeconds, 45);
      expect(announcer.appPassword, isNull);

      expect(
        configProblem({
          ...validConfig(),
          'hub': {
            'firehoseUrl': 'https://pds.example.com',
            'jetstreamUrl': 'ftp://bad.example.com',
          },
        }),
        contains('hub.jetstreamUrl'),
      );
      expect(
        configProblem({
          ...validConfig(),
          'hub': {
            'firehoseUrl': 'https://pds.example.com',
            'announcer': {'identifier': '', 'siteUrl': 'ftp://bad'},
          },
        }),
        contains('hub.announcer.identifier'),
      );
    });

    test('analytics is on by default and can be turned off', () {
      Map<String, Object?> withAnalytics(Object? analytics) => {
        ...validConfig(),
        'hub': {
          'firehoseUrl': 'https://pds.example.com',
          'analytics': analytics,
        },
      };

      expect(
        NodeConfig.fromJson(withAnalytics(null)).hub!.analyticsEnabled,
        isTrue,
      );
      expect(
        NodeConfig.fromJson(withAnalytics({})).hub!.analyticsEnabled,
        isTrue,
      );
      expect(
        NodeConfig.fromJson(
          withAnalytics({'enabled': true}),
        ).hub!.analyticsEnabled,
        isTrue,
      );
      expect(
        NodeConfig.fromJson(
          withAnalytics({'enabled': false}),
        ).hub!.analyticsEnabled,
        isFalse,
      );

      expect(
        configProblem(withAnalytics('yes')),
        contains('hub.analytics must be an object'),
      );
      expect(
        configProblem(
          withAnalytics({'enabled': 'no'}),
        ),
        contains('hub.analytics.enabled must be a boolean'),
      );
      // Browser reporting is its own switch, on by default. Turning it off
      // leaves analytics on: the runtime collector, rollups and queries
      // still work, the shell simply stops posting.
      expect(
        NodeConfig.fromJson(withAnalytics(null)).hub!.browserReporting,
        isTrue,
      );
      expect(
        NodeConfig.fromJson(withAnalytics({})).hub!.browserReporting,
        isTrue,
      );
      expect(
        NodeConfig.fromJson(
          withAnalytics({'browserReporting': true}),
        ).hub!.browserReporting,
        isTrue,
      );
      expect(
        NodeConfig.fromJson(
          withAnalytics({'browserReporting': false}),
        ).hub!.browserReporting,
        isFalse,
      );
      expect(
        NodeConfig.fromJson(
          withAnalytics({'enabled': true, 'browserReporting': false}),
        ).hub!.analyticsEnabled,
        isTrue,
      );
      expect(
        configProblem(
          withAnalytics({'browserReporting': 'no'}),
        ),
        contains('hub.analytics.browserReporting must be a boolean'),
      );
      // Runtime nodes name the runtimes this installation expects. Absent
      // means unrestricted (any worker token is a runtime), which is the
      // behaviour before the setting existed.
      expect(NodeConfig.fromJson(withAnalytics(null)).hub!.runtimeNodes, isNull);
      expect(NodeConfig.fromJson(withAnalytics({})).hub!.runtimeNodes, isNull);
      expect(
        NodeConfig.fromJson(
          withAnalytics({'runtimeNodes': ['runtime']}),
        ).hub!.runtimeNodes,
        ['runtime'],
      );
      expect(
        NodeConfig.fromJson(
          withAnalytics({
            'runtimeNodes': ['runtime', 'runtime-2'],
          }),
        ).hub!.runtimeNodes,
        ['runtime', 'runtime-2'],
      );
      expect(
        configProblem(withAnalytics({'runtimeNodes': 'runtime'})),
        contains('hub.analytics.runtimeNodes must be a list'),
      );
      expect(
        configProblem(
          withAnalytics({
            'runtimeNodes': ['runtime', 7],
          }),
        ),
        contains('hub.analytics.runtimeNodes must be a list'),
      );
      // Duplicates would make an expected-source count wrong: one node is
      // one reporter, however it is spelled in the list.
      expect(
        configProblem(
          withAnalytics({
            'runtimeNodes': ['runtime', 'runtime'],
          }),
        ),
        contains('hub.analytics.runtimeNodes must not repeat a node'),
      );
    });
  });

  group('ident (guest identity ladder)', () {
    test('absent by default: the ladder is off', () {
      final config = NodeConfig.fromJson(validConfig());
      expect(config.ident, isNull);
    });

    test('valid block parses with defaults', () {
      final config = NodeConfig.fromJson({
        ...validConfig(),
        'ident': {'pdsUrl': 'https://pds.example.com'},
      });
      final ident = config.ident!;
      expect(ident.pdsUrl, 'https://pds.example.com');
      expect(ident.serviceKey, isNull);
      expect(ident.handleDomain, isNull);
      expect(ident.nonceTtlSeconds, 300);
      expect(ident.sessionTtlSeconds, 2592000);
    });

    test('linkBlueskyGuests: off by default, parses, validates', () {
      final off = NodeConfig.fromJson({
        ...validConfig(),
        'ident': {'pdsUrl': 'https://pds.example.com'},
      });
      expect(off.ident!.linkBlueskyGuests, isFalse);

      final on = NodeConfig.fromJson({
        ...validConfig(),
        'ident': {
          'pdsUrl': 'https://pds.example.com',
          'linkBlueskyGuests': true,
        },
      });
      expect(on.ident!.linkBlueskyGuests, isTrue);

      expect(
        configProblem({
          ...validConfig(),
          'ident': {
            'pdsUrl': 'https://pds.example.com',
            'linkBlueskyGuests': 'yes',
          },
        }),
        contains('linkBlueskyGuests must be a boolean'),
      );
    });

    test('single-label handle domains are accepted (sandbox .test)', () {
      // PDS_SERVICE_HANDLE_DOMAINS=.test accepts exactly <label>.test —
      // 'test' is a valid handle domain for the sandbox.
      final config = NodeConfig.fromJson({
        ...validConfig(),
        'ident': {
          'pdsUrl': 'https://pds.example.com',
          'handleDomain': 'test',
        },
      });
      expect(config.ident!.handleDomain, 'test');
      // Multi-label domains still parse unchanged.
      expect(
        NodeConfig.fromJson({
          ...validConfig(),
          'ident': {
            'pdsUrl': 'https://pds.example.com',
            'handleDomain': 'play.example.com',
          },
        }).ident!.handleDomain,
        'play.example.com',
      );
    });

    test('full block parses; handleDomain and ttls validated', () {
      final config = NodeConfig.fromJson({
        ...validConfig(),
        'ident': {
          'pdsUrl': 'http://127.0.0.1:9',
          'serviceKey': 'svc',
          'handleDomain': 'play.example.com',
          'nonceTtlSeconds': 120,
          'sessionTtlSeconds': 86400,
        },
      });
      expect(config.ident!.handleDomain, 'play.example.com');
      expect(config.ident!.nonceTtlSeconds, 120);

      expect(
        configProblem({
          ...validConfig(),
          'ident': {'pdsUrl': 'ftp://nope'},
        }),
        contains('ident.pdsUrl must be an http(s) URL'),
      );
      expect(
        configProblem({
          ...validConfig(),
          'ident': {
            'pdsUrl': 'https://pds.example.com',
            'handleDomain': 'Not A Domain',
          },
        }),
        contains('ident.handleDomain must be a DNS domain'),
      );
      expect(
        configProblem({
          ...validConfig(),
          'ident': {
            'pdsUrl': 'https://pds.example.com',
            'nonceTtlSeconds': 1,
          },
        }),
        contains('nonceTtlSeconds must be an integer in 60-3600'),
      );
      expect(
        configProblem({
          ...validConfig(),
          'ident': {'pdsUrl': 'https://pds.example.com', 'wat': 1},
        }),
        contains('Unknown ident field: wat'),
      );
    });
  });
}
