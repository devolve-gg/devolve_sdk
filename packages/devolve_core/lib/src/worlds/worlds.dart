part of '../facade/devolve_facade.dart';

/// Deterministic AT Protocol-safe record key for custom per-World player or
/// authority records (`SHA-256` hex of `[gameScope, worldKey]`).
String worldRecordKey(String gameScope, String worldKey) =>
    _digest(jsonEncode([gameScope, worldKey]));

/// A newly published world or a directory entry. The directory supplies a
/// projection of the public fields. Joining always checks the current record.
final class World {
  World._(this._client, this.id, this.record, this._secret);

  final GameWorlds _client;
  final WorldId id;
  final WorldRecordData record;
  final String? _secret;

  String get ownerDid => id.hostDid;
  String get rkey => id.rkey;
  String get uri => id.atUri;
  String? get label => record.label;
  String get gameUri => record.gameUri;
  int get capacity => record.capacity;
  bool get listed => record.listed;
  WorldStatus get status => record.effectiveStatus();
  DateTime get createdAt => record.createdAt;
  DateTime? get expiresAt => record.expiresAt;

  /// Optional owner-managed configuration or slow-changing host state stored
  /// directly on the `gg.devolve.world` record.
  Object? get config => record.config;

  /// Deterministic AT Protocol record key for keying custom game records to
  /// this World (for example `user.setRecord('com.example.chess.moves', world.recordKey, ...)`).
  String get recordKey => worldRecordKey(_client.gameScope, id.key);

  /// A shareable URL for opening this World (`?world=<ownerDid>/<rkey>`, plus
  /// `#invite=<secret>` when invite-gated). Treat the full URL as a credential
  /// for invite-only Worlds. It never contains a player ticket.
  Uri createPlayLink() => _client.playUrl.replace(
    queryParameters: {'world': id.key},
    fragment: _secret == null ? null : 'invite=$_secret',
  );

  /// Alias for [createPlayLink].
  Uri createInvite() => createPlayLink();

  Future<WorldClient> join() => _client.join(createPlayLink());
}

/// One game's worlds on one explicitly configured server. Select the hosting
/// mode and origin in game configuration, never from an incoming invitation.
/// Only supply an anonymous HTTP client for public reads.
final class GameWorlds {
  GameWorlds._(
    this._facade, {
    required this.gameUri,
    required this.playUrl,
    required this.hosting,
    required Uri realtimeOrigin,
    this.gateway,
    this.plcDirectory,
    this.ticketProvider,
    this._publicClient,
  }) : _origin = Uri.parse(
         RealtimeEndpointPolicy([realtimeOrigin.toString()]).origins.single,
       ) {
    _facade._policy.requireTrusted(_origin);
    final game = _catalog.firstMatch(gameUri);
    if (game == null) throw const FormatException('Invalid game catalog URI');
    publisherDid = game[1]!;
    catalogRkey = game[2]!;
    publicDidDocumentUri(publisherDid);
    for (final uri in [playUrl, appView, ?gateway]) {
      RealtimeEndpointPolicy.originOf(uri);
      if (!{'http', 'https'}.contains(uri.scheme) ||
          uri.hasQuery ||
          ((uri == appView || uri == gateway) &&
              !{'', '/'}.contains(uri.path))) {
        throw ArgumentError(
          'Expected a clean play URL and HTTP service origins',
        );
      }
    }
  }

  static final _inviteFragment = RegExp(r'^invite=[a-zA-Z0-9_-]{43}$');
  static final _catalog = RegExp(
    r'^at://([^/]+)/gg\.devolve\.game\.catalog/'
    r'([234567a-z]{13}|[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?){2,})$',
  );
  static final _worldAtUri = RegExp(
    r'^at://([^/]+)/gg\.devolve\.world/'
    '($worldRkeyPattern)'
    r'$',
  );
  static final _keys = TidGenerator();

  final String gameUri;
  late final String publisherDid;
  late final String catalogRkey;
  String get gameScope => 'g/$publisherDid/$catalogRkey';

  /// Looks up the game's public authority account in AppView. Returns null
  /// until an authority has been provisioned for this game.
  Future<String?> get authorityDid async {
    final url = appView.resolveUri(
      Uri(pathSegments: ['', 'v1', 'games', publisherDid, catalogRkey]),
    );
    final detail = await _get(url, allowNotFound: true);
    final game = detail['game'];
    if (game == null && detail.isEmpty) return null;
    if (game is! Map || game['uri'] != gameUri) {
      throw const FormatException('Invalid game directory response');
    }
    final did = game['authorityDid'];
    if (did == null) return null;
    if (did is! String) {
      throw const FormatException('Invalid game authority DID');
    }
    publicDidDocumentUri(did, plcDirectory: plcDirectory);
    return did;
  }

  final DevolveWorlds _facade;
  Uri get appView => _facade.identity.nodeUrl;
  final Uri playUrl, _origin;
  final WorldHosting hosting;
  final Uri? gateway, plcDirectory;
  final http.Client? _publicClient;

  /// Called once per connection, including reconnects. The server verifies
  /// the authenticated DID when the record restricts access to specific DIDs.
  final Future<String> Function(WorldId id)? ticketProvider;

  /// A view of this game for one signed-in player.
  Game forUser(PlayerSession player) => Game._(this, player);

  WorldInvite _target(WorldId id, {String? secret, String route = 'play'}) =>
      WorldInvite.forPdsWorld(
        realtimeUrl: _origin,
        hostDid: id.hostDid,
        tid: id.rkey,
        route: route,
        invite: secret,
      );

  /// Returns `true` when [link] matches this game's configured [playUrl] and
  /// carries a syntactically valid `?world=<did>/<rkey>` (plus optional valid
  /// `#invite=<secret>` fragment).
  bool hasWorldLink(Uri link) {
    link = _hostedWorldLink(link);
    final query = link.queryParametersAll;
    final key = query['world']?.singleOrNull?.split('/');
    if (link.scheme != playUrl.scheme ||
        link.authority != playUrl.authority ||
        link.path != playUrl.path ||
        query.length != 1 ||
        key == null ||
        key.length != 2 ||
        !isWorldRkey(key.last) ||
        (link.hasFragment && !_inviteFragment.hasMatch(link.fragment))) {
      return false;
    }
    try {
      publicDidDocumentUri(key.first, plcDirectory: plcDirectory);
      return true;
    } on FormatException {
      return false;
    } on ArgumentError {
      return false;
    }
  }

  Uri _hostedWorldLink(Uri link) =>
      link.scheme == 'about' && link.path == 'srcdoc'
      ? hostedPageUrl() ?? link
      : link;

  /// Publishes under the player's DID. A managed world gets its module from
  /// the validated game release. Other hosts provide their own simulation.
  Future<World> create({
    required PlayerSession player,
    required int capacity,
    bool listed = false,
    bool requireInvite = false,
    Duration? lifetime,
    String? label,
    List<String>? allowedDids,
    Object? config,
    Object? init,
  }) async {
    publicDidDocumentUri(player.did, plcDirectory: plcDirectory);
    if (allowedDids != null && allowedDids.isEmpty) {
      throw ArgumentError('allowedDids must not be empty when provided');
    }
    final id = WorldId(player.did, _keys.next());
    final secret = requireInvite ? _newSecret() : null;
    if (lifetime != null && lifetime <= Duration.zero) {
      throw ArgumentError('World lifetime must be positive');
    }
    final workerCfg = hosting == WorldHosting.managed
        ? await _workerConfig(capacity)
        : const <String, dynamic>{};
    final storedConfig = _mergeWorldConfig(
      userConfig: config,
      init: init,
      workerConfig: workerCfg,
    );
    final now = DateTime.now().toUtc();
    final record = WorldRecordData(
      gameUri: gameUri,
      listed: listed,
      hosting: hosting,
      capacity: capacity,
      createdAt: now,
      expiresAt: lifetime == null ? null : now.add(lifetime),
      label: label,
      endpoint: _target(id).url.toString(),
      inviteHash: secret == null ? null : _digest(secret),
      allowedDids: allowedDids == null ? null : {player.did, ...allowedDids},
      config: storedConfig,
    );
    await player
        .publicRecords(worldCollection)
        .save(id.rkey, record.toJson(), createOnly: true);
    return World._(this, id, record, secret);
  }

  /// Updates an existing World record owned by [player] using CID CAS.
  Future<World> update({
    required PlayerSession player,
    required World world,
    String? label,
    bool clearLabel = false,
    int? capacity,
    bool? listed,
    bool? requireInvite,
    bool rotateInvite = false,
    List<String>? allowedDids,
    bool clearAllowedDids = false,
    WorldStatus? status,
    Duration? lifetime,
    bool clearExpiry = false,
    Object? config,
    bool clearConfig = false,
  }) async {
    if (world.ownerDid != player.did) {
      throw StateError('Only the world owner can update this world');
    }
    if (status == WorldStatus.expired) {
      throw ArgumentError.value(
        status,
        'status',
        'Cannot store expired directly; set a deadline or pause instead',
      );
    }
    if (lifetime != null && clearExpiry) {
      throw ArgumentError('Choose either lifetime or clearExpiry');
    }
    if (lifetime != null && lifetime <= Duration.zero) {
      throw ArgumentError('World lifetime must be positive');
    }
    if (config != null && clearConfig) {
      throw ArgumentError('Choose either config or clearConfig');
    }
    if (allowedDids != null && clearAllowedDids) {
      throw ArgumentError('Choose either allowedDids or clearAllowedDids');
    }
    if (allowedDids != null && allowedDids.isEmpty) {
      throw ArgumentError('allowedDids must not be empty when provided');
    }
    if (requireInvite == false && rotateInvite) {
      throw ArgumentError('Cannot rotateInvite when requireInvite is false');
    }
    final records = player.publicRecords(worldCollection);
    final existing = await records.load(world.id.rkey);
    if (existing == null) {
      throw StateError('World no longer exists');
    }
    final current = WorldRecordData.fromJson(existing.value);
    if (current.gameUri != gameUri) {
      throw StateError('World belongs to another game');
    }
    final nextCapacity = capacity ?? current.capacity;
    Map<String, dynamic> workerCfg = const <String, dynamic>{};
    if ((capacity != null || config != null || clearConfig) &&
        hosting == WorldHosting.managed) {
      workerCfg = await _workerConfig(nextCapacity);
    }
    final now = DateTime.now().toUtc();
    final DateTime? nextExpiry;
    if (clearExpiry) {
      nextExpiry = null;
    } else if (lifetime != null) {
      nextExpiry = now.add(lifetime);
    } else {
      nextExpiry = current.expiresAt;
    }
    String? nextSecret = world._secret;
    String? nextInviteHash = current.inviteHash;
    if (requireInvite == false) {
      nextSecret = null;
      nextInviteHash = null;
    } else if (rotateInvite ||
        (requireInvite == true && current.inviteHash == null)) {
      nextSecret = _newSecret();
      nextInviteHash = _digest(nextSecret);
    }
    final Set<String>? nextAllowedDids;
    if (clearAllowedDids) {
      nextAllowedDids = null;
    } else if (allowedDids != null) {
      nextAllowedDids = {player.did, ...allowedDids};
    } else {
      nextAllowedDids = current.allowedDids;
    }
    final Object? nextConfig;
    if (clearConfig) {
      nextConfig = workerCfg.isEmpty ? null : workerCfg;
    } else if (config != null) {
      nextConfig = _mergeWorldConfig(
        userConfig: config,
        init: null,
        workerConfig: workerCfg,
      );
    } else {
      nextConfig = current.config;
    }
    final updated = WorldRecordData(
      gameUri: current.gameUri,
      listed: listed ?? current.listed,
      hosting: current.hosting ?? hosting,
      status: status ?? current.status,
      capacity: nextCapacity,
      createdAt: current.createdAt,
      expiresAt: nextExpiry,
      label: clearLabel ? null : (label ?? current.label),
      endpoint: current.endpoint,
      inviteHash: nextInviteHash,
      allowedDids: nextAllowedDids,
      config: nextConfig,
    );
    await records.save(
      world.id.rkey,
      updated.toJson(),
      expectedCid: existing.cid,
    );
    return World._(this, world.id, updated, nextSecret);
  }

  /// Deletes a World definition record owned by [player].
  Future<void> delete({
    required PlayerSession player,
    required World world,
  }) async {
    if (world.ownerDid != player.did) {
      throw StateError('Only the world owner can delete this world');
    }
    await player.publicRecords(worldCollection).delete(world.id.rkey);
  }

  /// Lists only active listed worlds for this game and configured server.
  Future<List<World>> discover({
    String? ownerDid,
    String? hostDid,
    int limit = 50,
  }) async {
    if (limit < 1 || limit > 100) throw RangeError.range(limit, 1, 100);
    final filterOwner = ownerDid ?? hostDid;
    if (filterOwner != null) {
      publicDidDocumentUri(filterOwner, plcDirectory: plcDirectory);
    }
    final uri = appView
        .resolve('/v1/worlds')
        .replace(
          queryParameters: {
            'game': gameUri,
            'ownerDid': ?filterOwner,
            'status': WorldStatus.active.wireValue,
            'limit': '$limit',
          },
        );
    final items = (await _get(uri))['items'];
    if (items is! List) throw const FormatException('Invalid world directory');
    final worlds = <World>[];
    for (final row in items) {
      if (row is! Map<String, dynamic>) continue;
      final did = row['did'], key = row['rkey'];
      if (did is! String ||
          key is! String ||
          !isWorldRkey(key) ||
          (filterOwner != null && did != filterOwner)) {
        continue;
      }
      final id = WorldId(did, key);
      if (row['uri'] != id.atUri) continue;
      try {
        publicDidDocumentUri(did, plcDirectory: plcDirectory);
        final record = WorldRecordData.fromJson({
          for (final field in const [
            'game',
            'listed',
            'status',
            'capacity',
            'hosting',
            'label',
            'endpoint',
            'config',
            'createdAt',
            'expiresAt',
          ])
            if (row.containsKey(field)) field: row[field],
        });
        if (!record.listed || !_available(id, record)) {
          continue;
        }
        worlds.add(World._(this, id, record, null));
        if (worlds.length == limit) break;
      } on FormatException {
        // A malformed listing must not prevent the rest of the list loading.
        continue;
      }
    }
    return worlds;
  }

  /// Loads a specific World record directly from its owner's PDS by AT URI
  /// (`at://<ownerDid>/gg.devolve.world/<rkey>`). Returns `null` if
  /// the record does not exist; throws if it belongs to another game or server.
  Future<World?> getWorld(String atUri) async {
    final match = _worldAtUri.firstMatch(atUri);
    if (match == null || !isWorldRkey(match[2]!)) {
      throw const FormatException('Invalid world AT URI');
    }
    final id = WorldId(match[1]!, match[2]!);
    publicDidDocumentUri(id.hostDid, plcDirectory: plcDirectory);
    final entry = await PublicRepository(
      id.hostDid,
      plcDirectory: plcDirectory,
      client: _publicClient,
    ).collection(worldCollection).load(id.rkey);
    if (entry == null) return null;
    final record = WorldRecordData.fromJson(entry.value);
    if (!_matchesServer(id, record)) {
      throw StateError('World belongs to another game or server');
    }
    return World._(this, id, record, null);
  }

  bool _matchesServer(WorldId id, WorldRecordData record) =>
      record.gameUri == gameUri &&
      record.hosting == hosting &&
      (record.endpoint == null ||
          WorldInvite.validRoutes.any(
            (route) => Uri.parse(record.endpoint!) == _target(id, route: route).url,
          ));

  bool _available(WorldId id, WorldRecordData record) =>
      _matchesServer(id, record) &&
      record.effectiveStatus() == WorldStatus.active;

  /// Resolve directly against the world owner's PDS, including unlisted worlds.
  /// The link cannot change the trusted game, hosting mode or WebSocket origin.
  Future<World> resolve(Uri link) async {
    link = _hostedWorldLink(link);
    final query = link.queryParametersAll;
    final key = query['world']?.singleOrNull?.split('/');
    if (link.scheme != playUrl.scheme ||
        link.authority != playUrl.authority ||
        link.path != playUrl.path ||
        query.length != 1 ||
        key == null ||
        key.length != 2 ||
        !isWorldRkey(key.last) ||
        (link.hasFragment && !_inviteFragment.hasMatch(link.fragment))) {
      throw const FormatException('Invalid world invitation');
    }
    final id = WorldId(key.first, key.last);
    final secret = link.hasFragment
        ? link.fragment.substring('invite='.length)
        : null;
    final entry = await PublicRepository(
      id.hostDid,
      plcDirectory: plcDirectory,
      client: _publicClient,
    ).collection(worldCollection).load(id.rkey);
    if (entry == null) throw StateError('World no longer exists');
    final record = WorldRecordData.fromJson(entry.value);
    if (!_available(id, record)) {
      throw StateError('World is unavailable on this server');
    }
    if ((secret == null ? null : _digest(secret)) != record.inviteHash) {
      throw const FormatException('Missing or invalid world invitation');
    }
    return World._(this, id, record, secret);
  }

  /// Raw socket access for games with their own protocol.
  Future<WorldClient> join(Uri link) async =>
      _connect(await resolve(link), ticketProvider);

  Future<WorldClient> _connect(
    World world,
    Future<String> Function(WorldId)? provider, {
    String route = 'play',
  }) async {
    final id = world.id;
    final invite = _target(id, secret: world._secret, route: route);
    Future<Uri> mint() async {
      final ticket = await provider!(id);
      if (ticket.isEmpty) throw StateError('Missing play ticket');
      return invite.withTicket(ticket);
    }

    return _facade.join(
      provider == null
          ? invite
          : WorldInvite(url: await mint(), refreshToken: mint),
      reconnectWindow: const Duration(seconds: 12),
    );
  }

  Future<Map<String, dynamic>> _get(
    Uri url, {
    bool allowNotFound = false,
  }) async {
    final client = _publicClient ?? publicReadClient();
    try {
      final response = await client.send(
        http.Request('GET', url)..followRedirects = false,
      );
      if (response.statusCode != 200) {
        await response.stream.listen(null).cancel();
        if (allowNotFound && response.statusCode == 404) return {};
        throw http.ClientException(
          'World lookup failed (HTTP ${response.statusCode})',
          url,
        );
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.stream) {
        bytes.add(chunk);
        if (bytes.length > 2 * 1024 * 1024) {
          throw const FormatException('World response too large');
        }
      }
      final body = jsonDecode(utf8.decode(bytes.takeBytes()));
      if (body is! Map<String, dynamic>) {
        throw const FormatException('Invalid world response');
      }
      return body;
    } finally {
      if (_publicClient == null) client.close();
    }
  }
}

Object? _normalizeConfigJson(Object? value) => switch (value) {
  PhysicsSceneSource source => source.toJson(),
  Vec3 vec => vec.toJson(),
  Quat quat => quat.toJson(),
  Map map => <String, dynamic>{
    for (final entry in map.entries)
      '${entry.key}': _normalizeConfigJson(entry.value),
  },
  List list => [for (final item in list) _normalizeConfigJson(item)],
  _ => value,
};

Object? _mergeWorldConfig({
  required Object? userConfig,
  required Object? init,
  required Map<String, dynamic> workerConfig,
}) {
  final normalized = _normalizeConfigJson(userConfig);
  if (normalized == null && init == null && workerConfig.isEmpty) {
    return null;
  }
  if (normalized != null && normalized is! Map) {
    if (workerConfig.isEmpty && init == null) {
      return normalized;
    }
    return <String, dynamic>{
      'value': normalized,
      'init': ?init,
      ...workerConfig,
    };
  }
  final merged = <String, dynamic>{
    if (normalized is Map) ...Map<String, dynamic>.from(normalized),
    'init': ?init,
    ...workerConfig,
  };
  return merged.isEmpty ? null : merged;
}

String _newSecret() {
  final random = Random.secure();
  return base64Url
      .encode(List.generate(32, (_) => random.nextInt(256)))
      .replaceAll('=', '');
}

String _digest(String secret) => SHA256Digest()
    .process(utf8.encode(secret))
    .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
    .join();
