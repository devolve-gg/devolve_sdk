part of '../facade/devolve_facade.dart';

/// One configured game and its signed-in user.
final class Game {
  Game._(this.worlds, PlayerSession player, {Devolve? devolve})
    : user = AuthenticatedUser._(worlds, player, devolve: devolve);

  final GameWorlds worlds;
  final AuthenticatedUser user;
  String get uri => worlds.gameUri;
  Future<String?> get authorityDid => worlds.authorityDid;

  Future<World> createWorld({
    required int capacity,
    bool listed = false,
    bool requireInvite = false,
    Duration? lifetime,
    String? label,
    List<String>? allowedDids,
    Object? config,
    Object? init,
  }) => user.createWorld(
    capacity: capacity,
    listed: listed,
    requireInvite: requireInvite,
    lifetime: lifetime,
    label: label,
    allowedDids: allowedDids,
    config: config,
    init: init,
  );
}

/// The local signed-in player (guest or permanent AT Protocol account).
/// Credentials never travel in a [WorldMessage].
final class AuthenticatedUser {
  AuthenticatedUser._(this._game, PlayerSession session, {Devolve? devolve})
    : _devolve = devolve, // ignore: prefer_initializing_formals
      _player = session,
      did = session.did,
      handle = _handleOf(session);

  final GameWorlds _game;
  final PlayerSession _player;
  bool _closed = false;

  PlayerSession get _session {
    if (_closed) throw StateError('This player session has ended.');
    return _player;
  }

  final Devolve? _devolve;

  final String did;
  final String? handle;

  /// `true` when this user is backed by an auto-provisioned guest account.
  bool get isGuest => _player is GuestPlayerSession;

  @override
  bool operator ==(Object other) =>
      other is AuthenticatedUser && did == other.did;

  @override
  int get hashCode => did.hashCode;

  static String? _handleOf(PlayerSession session) {
    if (session is GuestPlayerSession) {
      return session.handle.isEmpty ? null : session.handle;
    }
    return authorizedSessionDetails(session)?.handle;
  }

  Future<String> Function(WorldId id) _requireTicketProvider() {
    final session = _session;
    var provider = _game.ticketProvider;
    final bearer = session is GuestPlayerSession
        ? session.session
        : authorizedSessionDetails(session)?.appViewSession;
    if (provider == null && bearer != null) {
      provider = (id) => _game._facade.identity.playTicket(
        bearerSession: bearer,
        hostDid: id.hostDid,
        tid: id.rkey,
      );
    }
    if (provider == null) {
      throw StateError('Configure a play ticket provider for this user');
    }
    return provider;
  }

  // ---- Worlds & Lifecycle --------------------------------------------------

  /// Publishes a `gg.devolve.world` record in this user's repository.
  Future<World> createWorld({
    required int capacity,
    bool listed = false,
    bool requireInvite = false,
    Duration? lifetime,
    String? label,
    List<String>? allowedDids,
    Object? config,
    Object? init,
  }) => _game.create(
    player: _session,
    capacity: capacity,
    listed: listed,
    requireInvite: requireInvite,
    lifetime: lifetime,
    label: label,
    allowedDids: allowedDids,
    config: config,
    init: init,
  );

  /// Updates settings or `config` on a World owned by this user
  /// (backed by CID CAS).
  Future<World> updateWorld(
    World world, {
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
  }) => _game.update(
    player: _session,
    world: world,
    label: label,
    clearLabel: clearLabel,
    capacity: capacity,
    listed: listed,
    requireInvite: requireInvite,
    rotateInvite: rotateInvite,
    allowedDids: allowedDids,
    clearAllowedDids: clearAllowedDids,
    status: status,
    lifetime: lifetime,
    clearExpiry: clearExpiry,
    config: config,
    clearConfig: clearConfig,
  );

  /// Temporarily suspends joins on a World without breaking play links.
  Future<World> pauseWorld(World world) =>
      updateWorld(world, status: WorldStatus.paused);

  /// Resumes a paused World (and optionally extends or clears its deadline).
  Future<World> resumeWorld(
    World world, {
    Duration? lifetime,
    bool clearExpiry = false,
  }) => updateWorld(
    world,
    status: WorldStatus.active,
    lifetime: lifetime,
    clearExpiry: clearExpiry,
  );

  /// Permanently removes a World definition record owned by this user.
  Future<void> deleteWorld(World world) =>
      _game.delete(player: _session, world: world);

  /// Connects to a World's stock relay channel (`/relay/<did>/<rkey>`),
  /// re-verifying the World record on its owner's PDS before minting a ticket.
  Future<WorldConnection<T>> connectRelay<T>(
    World world, {
    WorldMessageCodec<T>? codec,
  }) async {
    final verified = await _verifyWorld(world);
    final client = await _game._connect(
      verified,
      _requireTicketProvider(),
      route: 'relay',
    );
    final connection = WorldConnection<T>._(verified, this, client, codec);
    try {
      await connection._ready.future;
      return connection;
    } catch (_) {
      await connection.leave();
      rethrow;
    }
  }

  /// Connects to a World's managed 3D physics channel (`/physics/<did>/<rkey>`,
  /// fixed 20 Hz `ReactPhysics3D`). Returns a [PhysicsWorldConnection] for
  /// scene loading (`PhysicsWorldConnection.loadScene`), input streaming, and
  /// per-frame interpolation.
  Future<PhysicsWorldConnection> connectPhysics(World world) async {
    final verified = await _verifyWorld(world);
    final client = await _game._connect(
      verified,
      _requireTicketProvider(),
      route: 'physics',
    );
    final connection = PhysicsWorldConnection._(verified, this, client);
    try {
      await connection._initialize();
      return connection;
    } catch (_) {
      await connection.leave();
      rethrow;
    }
  }

  /// Connects to a World's custom WebAssembly channel (`/wasm/<did>/<rkey>`)
  /// and returns a raw [WorldClient] byte stream.
  Future<WorldClient> connectWasm(World world) async {
    final verified = await _verifyWorld(world);
    return _game._connect(verified, _requireTicketProvider(), route: 'wasm');
  }

  Future<World> _verifyWorld(World world) {
    if (world.gameUri != _game.gameUri) {
      throw ArgumentError('World belongs to another game');
    }
    return _game.resolve(world.createPlayLink());
  }

  // ---- Player Content ------------------------------------------------------

  /// Uploads binary data to this user's PDS and verifies its returned CID.
  Future<Blob> uploadBlob(Uint8List bytes, {required String mimeType}) =>
      _session.uploadBlob(bytes, mimeType: mimeType);

  /// Encodes and uploads a `.dphys` [PhysicsScene] to this user's PDS and
  /// returns a typed [BlobPhysicsScene] reference for `physics.loadScene`.
  Future<BlobPhysicsScene> uploadPhysicsScene(PhysicsScene scene) async {
    final blob = await uploadBlob(
      scene.toBytes(),
      mimeType: physicsSceneMimeType,
    );
    return BlobPhysicsScene(did: did, cid: blob.ref.link);
  }

  /// Creates or replaces a public record in this user's repository.
  Future<String> setRecord(
    String collection,
    String key,
    Map<String, dynamic> value, {
    String? expectedCid,
    bool createOnly = false,
  }) => _session
      .publicRecords(collection)
      .save(key, value, expectedCid: expectedCid, createOnly: createOnly);

  /// Reads one public record from this user's repository.
  Future<PlayerRecord?> getRecord(String collection, String key) =>
      _session.publicRecords(collection).load(key);

  /// Atomically reads, transforms, and saves a public record using CID CAS.
  Future<PlayerRecord> updateRecord(
    String collection,
    String key,
    FutureOr<Map<String, dynamic>> Function(Map<String, dynamic>? current)
    updater, {
    int maxRetries = 5,
  }) => _session
      .publicRecords(collection)
      .update(key, updater, maxRetries: maxRetries);

  /// Deletes a public record from this user's repository.
  Future<void> deleteRecord(
    String collection,
    String key, {
    String? expectedCid,
  }) =>
      _session.publicRecords(collection).delete(key, expectedCid: expectedCid);

  // ---- Account Linking -----------------------------------------------------

  /// Links this guest account to a permanent AT Protocol account, optionally
  /// migrating [migrateCollections] (records and referenced blobs) before
  /// deleting the guest copies when [deleteSource] is `true`.
  Future<AuthenticatedUser> linkAccount({
    required String handle,
    List<String>? migrateCollections,
    List<String>? collections,
    bool deleteSource = true,
    PlayerSession? targetSession,
    PdsEndpoint? targetEndpoint,
    http.Client? httpClient,
  }) async {
    final session = _session;
    if (session is! GuestPlayerSession) {
      throw StateError('Account is already linked to a permanent identity');
    }
    final toMigrate = migrateCollections ?? collections;
    final devolve = _devolve;
    final version = devolve?._changeSession();
    void checkActive() {
      if (_closed || version != devolve?._authVersion) {
        throw StateError('Account link superseded by a session change.');
      }
    }

    final permanentSession =
        targetSession ??
        await devolve?._resolveLinkSession(handle: handle, guest: session);
    if (permanentSession == null) {
      throw UnsupportedError(
        'Configure onLinkAccount or onSignIn on Devolve (or pass targetSession) '
        'to link a permanent AT Protocol account.',
      );
    }
    try {
      checkActive();
      if (permanentSession is GuestPlayerSession ||
          permanentSession.did == did) {
        throw ArgumentError('Choose a permanent account with a different DID.');
      }
      final appView = _game._facade.identity;
      final bearer = authorizedSessionDetails(permanentSession)?.appViewSession;
      if (bearer == null || bearer.isEmpty) {
        throw StateError(
          'Account linking requires a permanent AppView session.',
        );
      }
      Future<void> link() async {
        checkActive();
        await appView.linkGuest(
          guestDid: did,
          permanentDid: permanentSession.did,
          bearerSession: bearer,
        );
        checkActive();
      }

      if (toMigrate != null && toMigrate.isNotEmpty) {
        if (!session.canWritePds) {
          throw StateError(
            'The guest session has no PDS credential to migrate.',
          );
        }
        final source = PdsEndpoint(
          pdsUrl: session.pdsUrl!,
          did: session.did,
          accessToken: session.pdsAccessJwt!,
          client: httpClient ?? session.pdsClient,
        );
        final target = targetEndpoint ?? _endpointForSession(permanentSession);
        if (target.did != permanentSession.did) {
          throw ArgumentError(
            'The migration target must belong to the permanent account.',
          );
        }
        await migrateGuestRecords(
          source: source,
          target: target,
          collections: toMigrate,
          deleteSource: deleteSource,
          httpClient: httpClient,
          beforeSourceCleanup: link,
        );
      } else {
        await link();
      }
      checkActive();
    } catch (_) {
      if (targetSession == null) {
        if (devolve != null && version != devolve._authVersion) {
          await devolve._discard(permanentSession);
        } else {
          closeBrowserPlayer(permanentSession);
        }
      }
      rethrow;
    }

    final permanentUser = AuthenticatedUser._(
      _game,
      permanentSession,
      devolve: devolve,
    );
    devolve?._setCurrentUser(permanentUser);
    return permanentUser;
  }

  static PdsEndpoint _endpointForSession(PlayerSession session) {
    final details = authorizedSessionDetails(session);
    if (details == null) {
      throw StateError(
        'Provide targetEndpoint when migrating to a custom PlayerSession.',
      );
    }
    return PdsEndpoint(
      pdsUrl: details.pdsUrl,
      did: session.did,
      accessToken: details.accessToken,
      client: details.client,
    );
  }
}
