/// Fail-fast configuration shared by inline and file-based deployments.
///
/// Everything a self-contained Devolve node needs, in one JSON file. The
/// loader rejects unknown fields (the repo-wide config culture) and
/// reports **every** problem before refusing to start.
library;

/// `listen` — where the single HTTP listener binds.
class NodeListen {
  const NodeListen({required this.address, required this.port});
  final String address;
  final int port;
}

/// `auth.atproto` — the AT Protocol OAuth client settings (only read when
/// `auth.providers` includes `atproto`).
class NodeAuthAtproto {
  const NodeAuthAtproto({
    required this.clientName,
    required this.entrywayUrl,
    required this.plcDirectoryUrl,
  });

  /// Display name in the OAuth client metadata document.
  final String clientName;

  /// Entryway origin for `com.atproto.identity.resolveHandle`.
  final String entrywayUrl;

  /// PLC directory origin for `did:plc` document lookups.
  final String plcDirectoryUrl;
}

/// `publishEvents` — match events as public records
/// (`docs/shareable-rooms.md` §7). Ships OFF: without the block the node
/// requests only the read-only `atproto` scope at sign-in and publishes
/// nothing. Enabling it (a) asks players for repo-write scope at sign-in
/// and (b) arms the match-event publisher — per-player consent is still
/// required per event.
class NodePublishEvents {
  const NodePublishEvents({
    this.enabled = false,
    this.gameId = '',
    this.maxEventsPerMatch = 4,
    this.summaryOnly = true,
  });

  final bool enabled;

  /// Identifies the game in every published record; third parties filter
  /// the public feed on it. Required when enabled.
  final String gameId;

  /// Per-match cap on published events (rate guard, even for milestones).
  final int maxEventsPerMatch;

  /// When true (default) only `matchResult` summaries may be published;
  /// individual `achievement` events require opting out.
  final bool summaryOnly;
}

/// `ident` — the guest identity ladder (`/ident/*`: device accounts +
/// recovery keys, `docs/identity.md`). Absent (the default) = the
/// ladder is off and `/ident*` 404s.
class NodeIdent {
  const NodeIdent({
    required this.pdsUrl,
    this.serviceKey,
    this.handleDomain,
    required this.nonceTtlSeconds,
    required this.sessionTtlSeconds,
    this.linkBlueskyGuests = false,
    this.allowUnchallengedGuests = false,
  });

  /// The node's PDS origin: guest accounts are created there via the
  /// admin path a stock reference PDS supports (invite code + create).
  final String pdsUrl;

  /// The PDS **admin password** (`PDS_ADMIN_PASSWORD` on the PDS):
  /// basic auth `admin:<serviceKey>` mints the single-use invite code
  /// for each guest account (`com.atproto.server.createInviteCode`).
  /// Required — a stock PDS has no service-level creation mode.
  final String? serviceKey;

  /// Guest handle domain; defaults to the host of `publicBaseUrl`.
  final String? handleDomain;

  /// Recovery challenge nonce lifetime (default 300 s).
  final int nonceTtlSeconds;

  /// Guest session lifetime (default 30 days).
  final int sessionTtlSeconds;

  /// Identity linking (docs/identity.md → "Signing in with Bluesky"):
  /// when true, a successful OAuth PANEL sign-in may record (or resume)
  /// a bluesky DID ↔ guest DID mapping, and signing in with bluesky
  /// then resumes the linked guest DID. Default off — the operator
  /// opts into the auth-shortcut trust model.
  final bool linkBlueskyGuests;

  /// Explicit opt-out for requiring a CAPTCHA/PoW challenge verifier in
  /// production (`https://` publicBaseUrl).
  final bool allowUnchallengedGuests;
}

/// `auth` — which join-credential providers the node runs.
class NodeAuth {
  const NodeAuth({required this.providers, this.atproto});
  /// `guest` (control-plane-minted join tokens only) and/or `atproto`
  /// (OAuth sign-in mints DID-bearing join tokens).
  final List<String> providers;

  final NodeAuthAtproto? atproto;

  bool get atprotoEnabled => providers.contains('atproto');
}

/// `hub.announcer` — optional AT Protocol / Bluesky post announcer for newly
/// indexed catalog games.
class NodeHubAnnouncer {
  const NodeHubAnnouncer({
    required this.pdsUrl,
    required this.identifier,
    required this.siteUrl,
    this.appPassword,
    this.graceSeconds = 60,
  });

  /// PDS origin hosting the announcer's account (`com.atproto.server.createSession`).
  final String pdsUrl;

  /// Handle or DID of the announcing account.
  final String identifier;

  /// Site origin used to build canonical `/play/<handle>/<slug>` URLs.
  final String siteUrl;

  /// Optional inline App Password; prefer `ANNOUNCER_APP_PASSWORD` /
  /// `ANNOUNCER_APP_PASSWORD_FILE` in the runtime environment.
  final String? appPassword;

  /// Delay before posting so immediate unpublishes or blocks suppress the post.
  final int graceSeconds;
}

/// `hub` — the games hub (`/v1/games`, `/v1/activity`, `/hub/`): the
/// firehose the node consumes for catalog records, optional global Jetstream
/// subscription, optional announcer, and where its page links the publishing
/// docs. Absent: the hub is off.
class NodeHub {
  const NodeHub({
    required this.firehoseUrl,
    this.jetstreamUrl,
    this.jetstreamRewindSeconds = 86400,
    this.docsUrl,
    this.announcer,
    this.analyticsEnabled = true,
    this.browserReporting = true,
    this.runtimeNodes,
  });

  /// The repository firehose endpoint consumed
  /// (`wss://pds.example/xrpc/com.atproto.sync.subscribeRepos`); a PDS
  /// origin alone is rewritten to its subscribeRepos route.
  final String firehoseUrl;

  /// Optional filtered AT Protocol Jetstream WebSocket endpoint for indexing
  /// catalog/world records across external PDSes.
  final String? jetstreamUrl;

  /// Seconds to rewind on the first Jetstream connection when no saved cursor
  /// exists (default 86400 = 24 h).
  final int jetstreamRewindSeconds;

  /// The documentation page the hub's "list your game" box links to.
  final String? docsUrl;

  /// Optional Bluesky / AT Protocol post announcer for new games.
  final NodeHubAnnouncer? announcer;

  /// Whether the hub runs analytics at all (`hub.analytics.enabled`,
  /// default `true`). When false the directory still indexes and serves
  /// games, but no collector, rollup or analytics database is opened: the
  /// play-event and analytics queries answer `503`, and the internal worker
  /// play-event and runtime-sample routes are `404`.
  final bool analyticsEnabled;

  /// Whether the game shell reports browser play events
  /// (`hub.analytics.browserReporting`, default `true`). When false the
  /// gateway omits the `data-game` / `data-build-cid` attributes from the
  /// shell it serves, so the page never posts anything: reporting is
  /// switched off at the source rather than collected and dropped. The
  /// gateway learns the setting from `GET /v1/moderation`, the call it
  /// already makes before serving a published game.
  final bool browserReporting;

  /// The worker node IDs that count as runtimes for runtime analytics
  /// (`hub.analytics.runtimeNodes`). Null means unrestricted: any node with a
  /// worker token may post runtime samples and receive the daily pseudonym
  /// secret, which is the behaviour before the setting existed. A list names
  /// the runtimes this installation expects, so every other worker — the
  /// authority service, a records writer, an HTTP proxy — is refused 403 on
  /// the sample route and gets no day secret, and a day where fewer of them
  /// reported is marked `partial` rather than passing for complete.
  final List<String>? runtimeNodes;
}

/// A PDS origin (or a full subscribeRepos URL) as the WebSocket endpoint
/// the hub's firehose consumer connects to.
Uri firehoseEndpoint(Uri uri) => Uri.parse(
      uri
          .replace(
            scheme: uri.scheme == 'wss' || uri.scheme == 'https' ? 'wss' : 'ws',
            path: '/xrpc/com.atproto.sync.subscribeRepos',
            query: '',
            fragment: '',
          )
          // Dart prints empty query/fragment markers on a ws URL (`…?#`).
          .toString()
          .replaceFirst(RegExp(r'\?#$'), ''),
    );

/// `limits` — node-level ceilings and gate tuning.
class NodeLimits {
  const NodeLimits({
    required this.maxWorlds,
    required this.maxReservedCapacity,
    required this.idleTtlSeconds,
    required this.connectionsPerIpPerMinute,
  });

  final int maxWorlds;
  final int maxReservedCapacity;
  final int idleTtlSeconds;
  final int connectionsPerIpPerMinute;
}

/// Validated node configuration.
class NodeConfig {
  const NodeConfig({
    required this.listen,
    required this.publicBaseUrl,
    this.realtimeBaseUrl,
    required this.nodeSecret,
    required this.apiKeys,
    required this.dataDir,
    required this.allowedOrigins,
    this.trustedProxies = const [],
    this.adminDids = const [],
    required this.limits,
    required this.joinTokenTtlSeconds,
    required this.physics,
    this.auth = const NodeAuth(providers: ['guest']),
    this.publishEvents = const NodePublishEvents(),
    this.ident,
    this.hub,
  });

  static NodeConfig fromJson(Map<String, dynamic> json) {
    final problems = <String>[];
    _only(json, const {
      'listen',
      'publicBaseUrl',
      'realtimeBaseUrl',
      'nodeSecret',
      'apiKeys',
      'dataDir',
      'allowedOrigins',
      'allowAnyOrigin',
      'trustedProxies',
      'adminDids',
      'limits',
      'joinTokenTtlSeconds',
      'physics',
      'auth',
      'publishEvents',
      'ident',
      'hub',
    }, 'config', problems);

    var port = 8787;
    var address = '0.0.0.0';
    final listen = json['listen'];
    if (listen != null) {
      if (listen is! Map) {
        problems.add('listen must be an object');
      } else {
        _only(listen, const {'port', 'address'}, 'listen', problems);
        final rawPort = listen['port'] ?? port;
        // Unprivileged range only: the node runs as a non-root user and
        // TLS terminates at the reverse proxy, never here.
        if (rawPort is! int || rawPort < 1024 || rawPort > 65535) {
          problems.add('listen.port must be an integer in 1024-65535');
        } else {
          port = rawPort;
        }
        final rawAddress = listen['address'] ?? address;
        if (rawAddress is! String || rawAddress.isEmpty) {
          problems.add('listen.address must be a non-empty string');
        } else {
          address = rawAddress;
        }
      }
    }

    final publicBaseUrl = _requiredString(json, 'publicBaseUrl', problems);
    if (publicBaseUrl != null &&
        !publicBaseUrl.startsWith('https://') &&
        !publicBaseUrl.startsWith('http://')) {
      problems.add('publicBaseUrl must start with https:// (or http:// for '
          'local development)');
    }

    String? realtimeBaseUrl;
    final rawRealtime = json['realtimeBaseUrl'];
    if (rawRealtime != null) {
      if (rawRealtime is! String ||
          (!rawRealtime.startsWith('https://') &&
              !rawRealtime.startsWith('http://'))) {
        problems.add(
          'realtimeBaseUrl must start with https:// (or http:// for local development)',
        );
      } else {
        realtimeBaseUrl = rawRealtime;
      }
    }

    final isProduction = publicBaseUrl != null && publicBaseUrl.startsWith('https://');

    final nodeSecret = _requiredString(json, 'nodeSecret', problems);
    final minSecretLen = isProduction ? 32 : 16;
    if (nodeSecret != null && nodeSecret.length < minSecretLen) {
      problems.add('nodeSecret must be at least $minSecretLen characters');
    }

    final rawKeys = json['apiKeys'];
    final apiKeys = <String, String>{};
    if (rawKeys != null) {
      if (rawKeys is! Map) {
        problems.add('apiKeys must be an object (name -> key)');
      } else {
        for (final entry in rawKeys.entries) {
          if (entry.key is! String ||
              entry.value is! String ||
              (entry.value as String).length < 8) {
            problems
                .add('apiKeys.${entry.key} must be a string of >= 8 chars');
          } else {
            apiKeys[entry.key as String] = entry.value as String;
          }
        }
      }
    }

    final dataDir = _requiredString(json, 'dataDir', problems);

    final rawOrigins = json['allowedOrigins'] ?? const <String>[];
    final allowedOriginsValid =
        rawOrigins is List && rawOrigins.every((o) => o is String);
    if (!allowedOriginsValid) {
      problems.add('allowedOrigins must be a list of strings');
    }
    final allowedOrigins = allowedOriginsValid
        ? [for (final origin in rawOrigins) origin as String]
        : const <String>[];
    final rawAllowAnyOrigin = json['allowAnyOrigin'];
    if (rawAllowAnyOrigin != null && rawAllowAnyOrigin is! bool) {
      problems.add('allowAnyOrigin must be a boolean');
    }
    final allowAnyOrigin = rawAllowAnyOrigin == true;
    if (isProduction && allowedOrigins.isEmpty && !allowAnyOrigin) {
      problems.add(
        'allowedOrigins must be non-empty in production (https:// publicBaseUrl) '
        'unless allowAnyOrigin: true is explicitly set',
      );
    }

    final rawProxies = json['trustedProxies'] ?? const <String>[];
    final trustedProxiesValid = rawProxies is List &&
        rawProxies.every((p) => p is String && p.isNotEmpty);
    if (!trustedProxiesValid) {
      problems.add('trustedProxies must be a list of non-empty strings');
    }
    final trustedProxies = trustedProxiesValid
        ? [for (final proxy in rawProxies) proxy as String]
        : const <String>[];
    if (trustedProxies.contains('*')) {
      problems.add(
        'trustedProxies cannot contain wildcard "*"; specify explicit IP literals or CIDRs',
      );
    }

    final rawAdminDids = json['adminDids'] ?? const <String>[];
    final adminDidsValid = rawAdminDids is List &&
        rawAdminDids.every((d) => d is String && d.startsWith('did:'));
    if (!adminDidsValid) {
      problems.add('adminDids must be a list of DIDs (did:plc:…, did:web:…)');
    }
    final adminDids = adminDidsValid
        ? [for (final did in rawAdminDids) did as String]
        : const <String>[];

    var maxWorlds = 256;
    var maxReservedCapacity = 4096;
    var idleTtlSeconds = 300;
    var connectionsPerIpPerMinute = 60;
    final limits = json['limits'];
    if (limits != null) {
      if (limits is! Map) {
        problems.add('limits must be an object');
      } else {
        _only(
          limits,
          const {
            'maxWorlds',
            'maxReservedCapacity',
            'idleTtlSeconds',
            'connectionsPerIpPerMinute',
          },
          'limits',
          problems,
        );
        maxWorlds = _intIn(limits, 'maxWorlds', 1, 100000, 256, problems);
        maxReservedCapacity = _intIn(limits, 'maxReservedCapacity', 1,
            10000000, 4096, problems);
        idleTtlSeconds =
            _intIn(limits, 'idleTtlSeconds', 1, 86400, 300, problems);
        connectionsPerIpPerMinute = _intIn(
            limits, 'connectionsPerIpPerMinute', 1, 100000, 60, problems);
      }
    }

    var joinTokenTtlSeconds = 900;
    final rawTtl = json['joinTokenTtlSeconds'];
    if (rawTtl != null) {
      if (rawTtl is! int || rawTtl < 60 || rawTtl > 86400) {
        problems.add('joinTokenTtlSeconds must be an integer in 60-86400');
      } else {
        joinTokenTtlSeconds = rawTtl;
      }
    }

    var physics = true;
    final rawPhysics = json['physics'];
    if (rawPhysics != null && rawPhysics is! bool) {
      problems.add('physics must be a bool');
    } else if (rawPhysics is bool) {
      physics = rawPhysics;
    }

    var publishEvents = const NodePublishEvents();
    final rawPublish = json['publishEvents'];
    if (rawPublish != null) {
      if (rawPublish is! Map) {
        problems.add('publishEvents must be an object');
      } else {
        _only(rawPublish,
            const {'enabled', 'gameId', 'maxEventsPerMatch', 'summaryOnly'},
            'publishEvents', problems);
        final rawEnabled = rawPublish['enabled'];
        if (rawEnabled != null && rawEnabled is! bool) {
          problems.add('publishEvents.enabled must be a bool');
        }
        final enabled = rawEnabled == true;
        final rawGameId = rawPublish['gameId'];
        if (rawGameId != null &&
            (rawGameId is! String ||
                !RegExp(r'^[a-z][a-z0-9-]*(\.[a-z][a-z0-9-]*)+$')
                    .hasMatch(rawGameId))) {
          problems.add('publishEvents.gameId must be a reverse-domain id '
              'like com.yourgame');
        }
        if (enabled && rawGameId is! String) {
          problems.add('publishEvents.gameId is required when '
              'publishEvents is enabled');
        }
        final rawSummary = rawPublish['summaryOnly'];
        if (rawSummary != null && rawSummary is! bool) {
          problems.add('publishEvents.summaryOnly must be a bool');
        }
        publishEvents = NodePublishEvents(
          enabled: enabled,
          gameId: rawGameId is String ? rawGameId : '',
          maxEventsPerMatch: _intIn(
              rawPublish, 'maxEventsPerMatch', 1, 50, 4, problems),
          summaryOnly: rawSummary is bool ? rawSummary : true,
        );
      }
    }

    var auth = const NodeAuth(providers: ['guest']);
    final rawAuth = json['auth'];
    if (rawAuth != null) {
      if (rawAuth is! Map) {
        problems.add('auth must be an object');
      } else {
        _only(rawAuth, const {'providers', 'atproto'}, 'auth', problems);
        final rawProviders = rawAuth['providers'];
        if (rawProviders is! List ||
            rawProviders.isEmpty ||
            rawProviders.any((p) => p is! String) ||
            rawProviders.toSet().difference(const {'guest', 'atproto'})
                .isNotEmpty ||
            rawProviders.length != rawProviders.toSet().length) {
          problems.add('auth.providers must be a non-empty list drawn from '
              '[guest, atproto] without duplicates');
        } else {
          final providers = [
            for (final provider in rawProviders) provider as String,
          ];
          NodeAuthAtproto? atproto;
          final rawAtproto = rawAuth['atproto'];
          if (providers.contains('atproto')) {
            if (rawAtproto is! Map) {
              problems.add('auth.atproto is required when the atproto '
                  'provider is enabled');
            } else {
              _only(rawAtproto,
                  const {'clientName', 'entrywayUrl', 'plcDirectoryUrl'},
                  'auth.atproto', problems);
              final rawName = rawAtproto['clientName'];
              if (rawName != null && rawName is! String) {
                problems.add('auth.atproto.clientName must be a string');
              }
              String? url(String key) {
                final value = rawAtproto[key];
                if (value is! String || Uri.tryParse(value) == null ||
                    !(value.startsWith('https://') ||
                        value.startsWith('http://'))) {
                  problems.add('auth.atproto.$key must be an http(s) URL');
                  return null;
                }
                return value;
              }
              final entryway = url('entrywayUrl');
              final plc = url('plcDirectoryUrl');
              if (entryway != null && plc != null) {
                atproto = NodeAuthAtproto(
                  clientName: rawAtproto['clientName'] is String
                      ? rawAtproto['clientName'] as String
                      : 'Devolve node',
                  entrywayUrl: entryway,
                  plcDirectoryUrl: plc,
                );
              }
            }
          } else if (rawAtproto != null) {
            problems.add('auth.atproto is set but the atproto provider is '
                'not in auth.providers');
          }
          auth = NodeAuth(
            providers: List.unmodifiable(providers),
            atproto: atproto,
          );
        }
      }
    }

    NodeIdent? ident;
    final rawIdent = json['ident'];
    if (rawIdent != null) {
      if (rawIdent is! Map) {
        problems.add('ident must be an object');
      } else {
        _only(rawIdent, const {'pdsUrl', 'serviceKey', 'handleDomain',
            'nonceTtlSeconds', 'sessionTtlSeconds', 'linkBlueskyGuests',
            'allowUnchallengedGuests'},
            'ident', problems);
        final rawPds = rawIdent['pdsUrl'];
        if (rawPds is! String ||
            Uri.tryParse(rawPds) == null ||
            !(rawPds.startsWith('https://') ||
                rawPds.startsWith('http://'))) {
          problems.add('ident.pdsUrl must be an http(s) URL');
        }
        final rawServiceKey = rawIdent['serviceKey'];
        if (rawServiceKey != null && rawServiceKey is! String) {
          problems.add('ident.serviceKey must be a string');
        }
        final rawLink = rawIdent['linkBlueskyGuests'];
        if (rawLink != null && rawLink is! bool) {
          problems.add('ident.linkBlueskyGuests must be a boolean');
        }
        final rawAllowUnchallenged = rawIdent['allowUnchallengedGuests'];
        if (rawAllowUnchallenged != null && rawAllowUnchallenged is! bool) {
          problems.add('ident.allowUnchallengedGuests must be a boolean');
        }
        final rawDomain = rawIdent['handleDomain'];
        // A DNS-style domain, single-label allowed: a sandbox PDS with
        // PDS_SERVICE_HANDLE_DOMAINS=.test accepts exactly <label>.test
        // handles (verified live: anon-x.test creates, anon-x.scratch.test
        // is rejected InvalidHandle), so 'test' must be valid here too.
        // The generated handle anon-<6>.<domain> keeps atproto handle
        // syntax either way (validated on every /ident request).
        if (rawDomain != null &&
            (rawDomain is! String ||
                !RegExp(r'^[a-z0-9]([a-z0-9-]*[a-z0-9])?'
                        r'(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$')
                    .hasMatch(rawDomain))) {
          problems.add('ident.handleDomain must be a DNS domain like '
              'play.example.com (single label, e.g. test, allowed)');
        }
        if (rawPds is String) {
          ident = NodeIdent(
            pdsUrl: rawPds,
            serviceKey: rawServiceKey is String ? rawServiceKey : null,
            handleDomain: rawDomain is String ? rawDomain : null,
            nonceTtlSeconds:
                _intIn(rawIdent, 'nonceTtlSeconds', 60, 3600, 300, problems),
            sessionTtlSeconds: _intIn(
                rawIdent, 'sessionTtlSeconds', 3600, 31536000, 2592000,
                problems),
            linkBlueskyGuests: rawLink is bool ? rawLink : false,
            allowUnchallengedGuests:
                rawAllowUnchallenged is bool ? rawAllowUnchallenged : false,
          );
        }
      }
    }

    NodeHub? hub;
    final rawHub = json['hub'];
    if (rawHub != null) {
      if (rawHub is! Map) {
        problems.add('hub must be an object');
      } else {
        _only(
          rawHub,
          const {
            'firehoseUrl',
            'jetstreamUrl',
            'jetstreamRewindSeconds',
            'analytics',
            'docsUrl',
            'announcer',
          },
          'hub',
          problems,
        );
        // The repository firehose consumed: an explicit subscribeRepos
        // WebSocket URL, or a PDS origin (the ident block's by default)
        // rewritten to that route.
        final rawFirehose = rawHub['firehoseUrl'] ?? rawIdent?['pdsUrl'];
        final uri = rawFirehose is String ? Uri.tryParse(rawFirehose) : null;
        final schemeOk = uri != null &&
            const {'ws', 'wss', 'http', 'https'}.contains(uri.scheme);
        final pathOk = uri != null &&
            (uri.path.isEmpty ||
                uri.path == '/' ||
                uri.path == '/xrpc/com.atproto.sync.subscribeRepos');
        if (!schemeOk || !pathOk) {
          problems.add(
            'hub.firehoseUrl must be a PDS origin or its '
            '/xrpc/com.atproto.sync.subscribeRepos WebSocket URL',
          );
        }

        String? jetstreamUrl;
        final rawJetstream = rawHub['jetstreamUrl'];
        if (rawJetstream != null) {
          final jsUri =
              rawJetstream is String ? Uri.tryParse(rawJetstream) : null;
          if (jsUri == null ||
              jsUri.host.isEmpty ||
              !const {'ws', 'wss', 'http', 'https'}.contains(jsUri.scheme)) {
            problems.add(
              'hub.jetstreamUrl must be a ws://, wss://, http://, or https:// URL',
            );
          } else {
            jetstreamUrl = rawJetstream as String;
          }
        }
        final jetstreamRewindSeconds = _intIn(
          rawHub,
          'jetstreamRewindSeconds',
          0,
          604800,
          86400,
          problems,
        );

        final rawDocs = rawHub['docsUrl'];
        if (rawDocs != null && rawDocs is! String) {
          problems.add('hub.docsUrl must be a string');
        }

        // Analytics is on with the hub unless this says otherwise. Turning
        // it off keeps the directory and drops the collector, the rollups
        // and the stored rows: an installation that does not want to measure
        // players should not need to delete a database file to say so.
        var analyticsEnabled = true;
        var browserReporting = true;
        List<String>? runtimeNodes;
        final rawAnalytics = rawHub['analytics'];
        if (rawAnalytics != null) {
          if (rawAnalytics is! Map) {
            problems.add('hub.analytics must be an object');
          } else {
            _only(
              rawAnalytics,
              const {'enabled', 'browserReporting', 'runtimeNodes'},
              'hub.analytics',
              problems,
            );
            final enabled = rawAnalytics['enabled'];
            if (enabled != null && enabled is! bool) {
              problems.add('hub.analytics.enabled must be a boolean');
            } else if (enabled is bool) {
              analyticsEnabled = enabled;
            }
            final reporting = rawAnalytics['browserReporting'];
            if (reporting != null && reporting is! bool) {
              problems.add('hub.analytics.browserReporting must be a boolean');
            } else if (reporting is bool) {
              browserReporting = reporting;
            }
            final rawNodes = rawAnalytics['runtimeNodes'];
            if (rawNodes != null) {
              if (rawNodes is! List ||
                  rawNodes.any(
                    (node) =>
                        node is! String ||
                        node.isEmpty ||
                        node.trim() != node ||
                        node.length > 64,
                  )) {
                problems.add(
                  'hub.analytics.runtimeNodes must be a list of worker node '
                  'IDs (the names in WORKER_INTERNAL_TOKENS)',
                );
              } else if (rawNodes.toSet().length != rawNodes.length) {
                problems.add('hub.analytics.runtimeNodes must not repeat a node');
              } else {
                runtimeNodes = [for (final node in rawNodes) node as String];
              }
            }
          }
        }

        NodeHubAnnouncer? announcer;
        final rawAnnouncer = rawHub['announcer'];
        if (rawAnnouncer != null) {
          if (rawAnnouncer is! Map) {
            problems.add('hub.announcer must be an object');
          } else {
            _only(
              rawAnnouncer,
              const {
                'pdsUrl',
                'identifier',
                'siteUrl',
                'appPassword',
                'graceSeconds',
              },
              'hub.announcer',
              problems,
            );
            final rawPds = rawAnnouncer['pdsUrl'] ??
                (rawIdent is Map ? rawIdent['pdsUrl'] : null);
            final pdsOk = rawPds is String &&
                rawPds.isNotEmpty &&
                (rawPds.startsWith('https://') || rawPds.startsWith('http://'));
            if (!pdsOk) {
              problems.add(
                'hub.announcer.pdsUrl must start with https:// (or http:// for local development)',
              );
            }
            final rawIdentifier = rawAnnouncer['identifier'];
            final idOk = rawIdentifier is String && rawIdentifier.trim().isNotEmpty;
            if (!idOk) {
              problems.add('hub.announcer.identifier is required (non-empty string)');
            }
            final rawSite = rawAnnouncer['siteUrl'];
            final siteOk = rawSite is String &&
                rawSite.isNotEmpty &&
                (rawSite.startsWith('https://') ||
                    rawSite.startsWith('http://'));
            if (!siteOk) {
              problems.add(
                'hub.announcer.siteUrl must start with https:// (or http:// for local development)',
              );
            }
            final rawPass = rawAnnouncer['appPassword'];
            if (rawPass != null && (rawPass is! String || rawPass.isEmpty)) {
              problems.add(
                'hub.announcer.appPassword must be a non-empty string when set',
              );
            }
            final graceSeconds = _intIn(
              rawAnnouncer,
              'graceSeconds',
              0,
              3600,
              60,
              problems,
            );
            if (pdsOk && idOk && siteOk) {
              announcer = NodeHubAnnouncer(
                pdsUrl: rawPds,
                identifier: rawIdentifier.trim(),
                siteUrl: rawSite,
                appPassword: rawPass is String ? rawPass : null,
                graceSeconds: graceSeconds,
              );
            }
          }
        }

        if (schemeOk && pathOk) {
          hub = NodeHub(
            firehoseUrl: firehoseEndpoint(uri).toString(),
            jetstreamUrl: jetstreamUrl,
            jetstreamRewindSeconds: jetstreamRewindSeconds,
            docsUrl: rawDocs is String ? rawDocs : null,
            announcer: announcer,
            analyticsEnabled: analyticsEnabled,
            browserReporting: browserReporting,
            runtimeNodes: runtimeNodes,
          );
        }
      }
    }

    if (problems.isNotEmpty) {
      throw FormatException(
        'invalid node config:\n  - ${problems.join('\n  - ')}',
      );
    }
    return NodeConfig(
      listen: NodeListen(address: address, port: port),
      publicBaseUrl: publicBaseUrl!,
      realtimeBaseUrl: realtimeBaseUrl,
      nodeSecret: nodeSecret!,
      apiKeys: Map.unmodifiable(apiKeys),
      dataDir: dataDir!,
      allowedOrigins: List.unmodifiable(allowedOrigins),
      trustedProxies: List.unmodifiable(trustedProxies),
      adminDids: List.unmodifiable(adminDids),
      limits: NodeLimits(
        maxWorlds: maxWorlds,
        maxReservedCapacity: maxReservedCapacity,
        idleTtlSeconds: idleTtlSeconds,
        connectionsPerIpPerMinute: connectionsPerIpPerMinute,
      ),
      joinTokenTtlSeconds: joinTokenTtlSeconds,
      physics: physics,
      auth: auth,
      publishEvents: publishEvents,
      ident: ident,
      hub: hub,
    );
  }

  final NodeListen listen;

  /// Public base URL of the AppView (`https://api.devolve.gg`).
  final String publicBaseUrl;

  /// Optional separate realtime server origin (`https://realtime.devolve.gg`).
  /// When set, `/play/*` WebSocket upgrades are disabled on this AppView and
  /// minted session URLs point to [realtimeBaseUrl].
  final String? realtimeBaseUrl;

  /// HMAC secret for join/creator tokens (>= 16 chars).
  final String nodeSecret;

  /// Service keys by name (v0: static from config; per-game keys later).
  final Map<String, String> apiKeys;

  /// Node data dir (SQLite file lives here).
  final String dataDir;

  /// Origin allowlist; empty allows all (local development).
  final List<String> allowedOrigins;

  /// Reverse-proxy peer IPs trusted to supply `X-Forwarded-For` (`'*'`
  /// trusts any direct proxy). Empty by default.
  final List<String> trustedProxies;

  /// OAuth identities authorized for AppView operator requests.
  final List<String> adminDids;

  final NodeLimits limits;

  final int joinTokenTtlSeconds;

  /// Whether an embedded node may register a supplied physics backend.
  /// Disable for control-only nodes.
  final bool physics;

  /// Join-credential providers (`docs/identity.md`).
  final NodeAuth auth;

  /// Match events as public records — off by default
  /// (`docs/shareable-rooms.md` §7).
  final NodePublishEvents publishEvents;

  /// Guest identity ladder (`/ident/*`); null when off (the default).
  final NodeIdent? ident;

  /// The games hub; null when off (the default).
  final NodeHub? hub;
}

void _only(Map json, Set<String> allowed, String what, List<String> problems) {
  for (final key in json.keys) {
    if (!allowed.contains(key)) {
      problems.add('Unknown $what field: $key');
    }
  }
}

String? _requiredString(
  Map<String, dynamic> json,
  String key,
  List<String> problems,
) {
  final value = json[key];
  if (value is! String || value.isEmpty) {
    problems.add('$key is required (non-empty string)');
    return null;
  }
  return value;
}

int _intIn(Map json, String key, int min, int max, int fallback,
    List<String> problems) {
  final value = json[key];
  if (value == null) return fallback;
  if (value is! int || value < min || value > max) {
    problems.add('$key must be an integer in $min-$max');
    return fallback;
  }
  return value;
}
