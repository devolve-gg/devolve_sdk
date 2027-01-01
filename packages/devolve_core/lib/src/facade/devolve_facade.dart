import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:atproto_core/atproto_core.dart' show TidGenerator;
import 'package:devolve_realtime/client.dart';
import 'package:http/http.dart' as http;
import 'package:pointycastle/digests/sha256.dart';

import '../agents/design_mode.dart';
import '../agents/hosted_design_mode.dart'
    if (dart.library.js_interop) '../agents/hosted_design_mode_web.dart';
import '../identity/browser_player_native.dart'
    if (dart.library.js_interop) '../identity/browser_player_web.dart';
import '../identity/guest_account_client.dart';
import '../identity/guest_account_store.dart';
import '../identity/guest_migration.dart';
import '../identity/player_oauth.dart'
    show hostedAppView, receivePlayerOAuthReturn;
import '../records/public_did.dart';
import '../records/public_get.dart'
    if (dart.library.js_interop) '../records/public_get_web.dart';
import '../records/public_records.dart';

export '../agents/design_mode.dart' show DesignModeController, DesignTool;
export '../identity/browser_player_native.dart'
    if (dart.library.js_interop) '../identity/browser_player_web.dart'
    show completePlayerOAuthCallback;
export '../identity/es256.dart';
export '../identity/guest_account_client.dart'
    show GuestIdentityException, GuestPlayerSession, DevolveIdentity;
export '../identity/guest_account_store.dart';
export '../identity/guest_account_store_memory.dart'
    if (dart.library.js_interop) '../identity/guest_account_store_web.dart'
    show defaultGuestAccountStore, encryptedBrowserGuestAccountStore;

part '../worlds/worlds.dart';
part '../worlds/release.dart';
part '../worlds/user.dart';
part '../worlds/world_connection.dart';
part '../worlds/physics_connection.dart';

/// Host callback that completes AT Protocol OAuth sign-in for [handle] and
/// returns an authorized [PlayerSession].
typedef SignInHandler =
    Future<PlayerSession> Function({required String handle});

/// Host callback that completes AT Protocol OAuth account linking for [handle]
/// from an active [guest] session and returns the permanent [PlayerSession].
typedef LinkAccountHandler =
    Future<PlayerSession> Function({
      required String handle,
      required GuestPlayerSession guest,
    });

/// Join socket invitations or scope creation and discovery to one game.
final class DevolveWorlds {
  DevolveWorlds({
    required this.identity,
    Iterable<String> allowedRealtimeOrigins = const [],
  }) : _policy = RealtimeEndpointPolicy(
         allowedRealtimeOrigins.isEmpty
             ? [identity.nodeUrl.origin]
             : allowedRealtimeOrigins,
       );

  final DevolveIdentity identity;
  final RealtimeEndpointPolicy _policy;
  Set<String> get allowedRealtimeOrigins => _policy.origins;

  /// Bind the publisher's game to one configured realtime origin. Pass only
  /// an anonymous HTTP client for public directory, release and PDS reads.
  GameWorlds forGame({
    required String gameUri,
    required Uri playUrl,
    required WorldHosting hosting,
    required Uri realtimeOrigin,
    Uri? gateway,
    Uri? plcDirectory,
    Future<String> Function(WorldId id)? ticketProvider,
    http.Client? publicClient,
  }) => GameWorlds._(
    this,
    gameUri: gameUri,
    playUrl: playUrl,
    hosting: hosting,
    realtimeOrigin: realtimeOrigin,
    gateway: gateway,
    plcDirectory: plcDirectory,
    ticketProvider: ticketProvider,
    publicClient: publicClient,
  );

  /// Joins (or resumes) the world [invite] points at. With [identity]
  /// (a [GuestPlayerSession] from [DevolveIdentity.ensureGuest]),
  /// reconnects acquire fresh DID-bearing tickets through the guest
  /// session; otherwise they use [WorldInvite.refreshToken] when set.
  ///
  /// Resolves when the socket opens. Listen to [WorldClient.messages] for game frames.
  Future<WorldClient> join(
    WorldInvite invite, {
    GuestPlayerSession? identity,
    Duration? reconnectWindow,
  }) async {
    Future<Uri> Function()? refresher = invite.refreshToken;
    var connectUri = invite.url;
    _policy.requireTrusted(invite.url);
    if (!const {'ws', 'wss'}.contains(invite.url.scheme) ||
        invite.worldKey.isEmpty) {
      throw ArgumentError('Expected a WebSocket world invitation');
    }
    if (identity != null) {
      Future<Uri> mintUrl() async {
        _policy.requireTrusted(invite.url);
        final ticket = await this.identity.playTicket(
          bearerSession: identity.session,
          hostDid: invite.hostDid,
          tid: invite.tid,
        );
        return invite.withTicket(ticket);
      }

      refresher = mintUrl;
      if (invite.ticket.isEmpty) {
        connectUri = await mintUrl();
      }
    }
    final client = WorldClient(
      uri: connectUri,
      allowedRealtimeOrigins: allowedRealtimeOrigins,
      ticketRefresher: refresher,
      reconnectWindow: reconnectWindow,
    );
    try {
      await client.connect();
      return client;
    } on Exception {
      await client.close();
      // Native socket errors may contain the entire URL, including credentials.
      if (!connectUri.hasQuery) rethrow;
      throw StateError('Could not connect to the world on ${connectUri.host}');
    }
  }
}

/// The Devolve player SDK facade — one object, one import
/// (`package:devolve_core/devolve_core.dart`).
///
/// Configure with a game catalog AT URI for the full game SDK surface:
/// ```dart
/// final devolve = Devolve(
///   game: 'at://did:plc:.../gg.devolve.game.catalog/3k2a222222223',
/// );
/// final user = await devolve.signInAsGuest();
/// final world = await user.createWorld(capacity: 8, listed: true);
/// final connection = await user.joinWorld<Map<String, dynamic>>(world);
/// ```
///
/// Or pass a node URL directly for low-level [identity] and [worlds] access:
/// ```dart
/// final devolve = Devolve('https://worlds.example.com');
/// ```
final class Devolve {
  static final Uri defaultAppViewOrigin = Uri.https('api.devolve.gg');
  static final Uri defaultRealtimeOrigin = Uri.https('realtime.devolve.gg');

  /// Or use [Devolve.node] for low-level [identity] and [worlds] access without
  /// binding a game catalog URI:
  /// ```dart
  /// final devolve = Devolve.node('https://worlds.example.com');
  /// ```
  Devolve({
    String? game,
    String? gameUri,
    Uri? appView,
    Uri? realtimeOrigin,
    Uri? playUrl,
    Uri? gateway,
    Uri? plcDirectory,
    Uri? oauthClientId,
    bool serverSideOAuth = false,
    WorldHosting hosting = WorldHosting.managed,
    http.Client? httpClient,
    http.Client? publicClient,
    GuestAccountStore? accountStore,
    Iterable<String> allowedRealtimeOrigins = const [],
    Future<String> Function(WorldId id)? ticketProvider,
    SignInHandler? onSignIn,
    LinkAccountHandler? onLinkAccount,
    AgentSocketConnector? agentSocketConnector,
  }) : _onSignIn = onSignIn, // ignore: prefer_initializing_formals
       _oauthClientId = oauthClientId, // ignore: prefer_initializing_formals
       _serverSideOAuth =
           serverSideOAuth, // ignore: prefer_initializing_formals
       _onLinkAccount = onLinkAccount, // ignore: prefer_initializing_formals
       _agentSocketConnector =
           agentSocketConnector, // ignore: prefer_initializing_formals
       identity = DevolveIdentity(
         nodeUrl: appView ?? hostedAppView() ?? defaultAppViewOrigin,
         httpClient: httpClient,
         store: accountStore,
       ) {
    receivePlayerOAuthReturn();
    if (game != null && gameUri != null && game != gameUri) {
      throw ArgumentError(
        'Specify either game or gameUri, not two different URIs',
      );
    }
    final resolvedGameUri = game ?? gameUri;
    if (resolvedGameUri == null) {
      throw ArgumentError(
        'Provide game (catalog AT URI) or use Devolve.node()',
      );
    }
    final effectiveRealtimeOrigin =
        realtimeOrigin ?? hostedRealtimeOrigin() ?? defaultRealtimeOrigin;
    _realtimeOrigin = effectiveRealtimeOrigin;

    final origins = allowedRealtimeOrigins.isEmpty
        ? <String>{
            effectiveRealtimeOrigin.origin,
            identity.nodeUrl.origin,
          }.toList()
        : allowedRealtimeOrigins;
    worlds = DevolveWorlds(identity: identity, allowedRealtimeOrigins: origins);

    final resolvedPlayUrl =
        playUrl ?? _defaultPlayUrl(effectiveRealtimeOrigin, resolvedGameUri);
    _game = worlds.forGame(
      gameUri: resolvedGameUri,
      playUrl: resolvedPlayUrl,
      hosting: hosting,
      realtimeOrigin: effectiveRealtimeOrigin,
      gateway: gateway,
      plcDirectory: plcDirectory,
      ticketProvider: ticketProvider,
      publicClient: publicClient,
    );
  }

  /// Low-level constructor scoped to a single node origin without binding a
  /// game catalog URI. Use `worlds.forGame(...)` or `worlds.join(...)`.
  Devolve.node(
    String nodeUrl, {
    http.Client? httpClient,
    GuestAccountStore? accountStore,
    Iterable<String> allowedRealtimeOrigins = const [],
    AgentSocketConnector? agentSocketConnector,
  }) : _onSignIn = null,
       _oauthClientId = null,
       _serverSideOAuth = true,
       _onLinkAccount = null,
       // ignore: prefer_initializing_formals
       _agentSocketConnector = agentSocketConnector,
       identity = DevolveIdentity(
         nodeUrl: Uri.parse(nodeUrl),
         httpClient: httpClient,
         store: accountStore,
       ) {
    _realtimeOrigin = identity.nodeUrl;
    worlds = DevolveWorlds(
      identity: identity,
      allowedRealtimeOrigins: allowedRealtimeOrigins,
    );
  }

  /// The guest identity ladder (`/ident/*`).
  final DevolveIdentity identity;

  /// Low-level world joining and game binding.
  late final DevolveWorlds worlds;

  late final Uri _realtimeOrigin;
  GameWorlds? _game;
  final SignInHandler? _onSignIn;
  final Uri? _oauthClientId;
  final bool _serverSideOAuth;
  final LinkAccountHandler? _onLinkAccount;
  final AgentSocketConnector? _agentSocketConnector;
  AuthenticatedUser? _currentUser;
  int _authVersion = 0;
  bool _signingIn = false;
  Future<AuthenticatedUser?>? _restoring;
  DesignModeController? _designMode;

  /// The configured game catalog AT URI, or `null` when constructed without a game.
  String? get gameUri => _game?.gameUri;

  /// The publisher DID derived from [gameUri].
  String get publisherDid => _requireGame().publisherDid;

  /// Canonical authority scope (`g/<publisherDid>/<catalogRkey>`) for this game.
  String get gameScope => _requireGame().gameScope;

  /// The bound [GameWorlds] controller for this game.
  GameWorlds get game => _requireGame();

  /// Public DID of the provisioned game authority, when available.
  Future<String?> get authorityDid => game.authorityDid;

  GameWorlds _requireGame() {
    final g = _game;
    if (g == null) {
      throw StateError(
        'Configure Devolve(game: ...) to use game-scoped SDK methods.',
      );
    }
    return g;
  }

  // ---- Authentication ------------------------------------------------------

  /// Restores the existing device guest account or provisions a fresh one.
  Future<AuthenticatedUser> signInAsGuest({
    String? handle,
    String? challengeToken,
  }) {
    return _signIn(
      () =>
          identity.ensureGuest(handle: handle, challengeToken: challengeToken),
    );
  }

  /// Alias for [signInAsGuest].
  Future<AuthenticatedUser> ensureGuest({
    String? handle,
    String? challengeToken,
  }) => signInAsGuest(handle: handle, challengeToken: challengeToken);

  /// Signs in with an AT Protocol handle using the game's public OAuth client.
  Future<AuthenticatedUser> signIn({required String handle}) {
    final handler = _onSignIn;
    return _signIn(
      () => handler == null ? _signInPlayer(handle) : handler(handle: handle),
    );
  }

  int _changeSession({bool signingIn = false}) {
    _signingIn = signingIn;
    _restoring = null;
    identity.cancelPendingGuestRequests();
    return ++_authVersion;
  }

  Future<AuthenticatedUser> _signIn(
    Future<PlayerSession> Function() start,
  ) async {
    final game = _requireGame();
    final version = _changeSession(signingIn: true);
    try {
      final session = await start();
      if (version != _authVersion) {
        await _discard(session);
        throw StateError('Sign-in superseded by a session change.');
      }
      final user = AuthenticatedUser._(game, session, devolve: this);
      _setCurrentUser(user);
      return user;
    } finally {
      if (version == _authVersion) _signingIn = false;
    }
  }

  /// Returns the active user or restores a saved guest without creating one.
  Future<AuthenticatedUser?> currentUser() async {
    if (_currentUser != null || _signingIn) return _currentUser;
    return _restoring ??= _restoreGuest(_authVersion);
  }

  Future<AuthenticatedUser?> _restoreGuest(int version) async {
    try {
      final session = await identity.recover();
      if (version != _authVersion) {
        await _discard(session);
        return _currentUser;
      }
      final user = AuthenticatedUser._(_requireGame(), session, devolve: this);
      _setCurrentUser(user);
      return user;
    } on GuestIdentityException catch (error) {
      if (error.code == 'superseded') return _currentUser;
      if (error.code == 'no_account' || error.unknownDid) return null;
      rethrow;
    } finally {
      if (version == _authVersion) _restoring = null;
    }
  }

  /// Makes an externally obtained [PlayerSession] the active player.
  AuthenticatedUser attachSession(PlayerSession session) {
    final user = AuthenticatedUser._(_requireGame(), session, devolve: this);
    _changeSession();
    _setCurrentUser(user);
    return user;
  }

  static String? _bearer(PlayerSession? session) {
    if (session == null) return null;
    if (session is GuestPlayerSession) return session.session;
    return authorizedSessionDetails(session)?.appViewSession;
  }

  Future<void> _discard(PlayerSession session) async {
    final active = _currentUser?._session;
    if (identical(session, active)) return;
    closeBrowserPlayer(session);
    final token = _bearer(session);
    if (token != null && token != _bearer(active)) {
      await identity.revokeSession(token);
    }
  }

  /// Invalidates the active user and revokes AppView sessions. Local cleanup
  /// still runs if revocation fails. Only [clearGuest] deletes the device key.
  Future<void> signOut({bool clearGuest = false}) async {
    _changeSession();
    final previous = _currentUser;
    _currentUser = null;
    final session = previous?._session;
    previous?._closed = true;
    try {
      closeBrowserPlayer(session);
    } finally {
      await identity.signOut(
        bearerSession: _bearer(session),
        clearGuest: clearGuest,
      );
    }
  }

  void _setCurrentUser(AuthenticatedUser user) {
    final previous = _currentUser;
    if (previous != null) {
      final session = previous._session;
      previous._closed = true;
      if (!identical(session, user._session)) closeBrowserPlayer(session);
    }
    _currentUser = user;
  }

  Future<PlayerSession> _signInPlayer(String handle) {
    final browser = _serverSideOAuth
        ? null
        : signInBrowserPlayer(
            handle,
            appView: identity.nodeUrl,
            clientId: _oauthClientId,
            plcDirectory: _requireGame().plcDirectory,
          );
    return browser ??
        identity.signIn(handle: handle, game: _requireGame().gameUri);
  }

  Future<PlayerSession?> _resolveLinkSession({
    required String handle,
    required GuestPlayerSession guest,
  }) async {
    if (_onLinkAccount != null) {
      return _onLinkAccount(handle: handle, guest: guest);
    }
    if (_onSignIn != null) {
      return _onSignIn(handle: handle);
    }
    return _signInPlayer(handle);
  }

  // ---- Worlds & Public Repositories ----------------------------------------

  /// Lists active, publicly listed Worlds for this game (optionally filtered to
  /// one [ownerDid], such as [publisherDid] for official shards).
  Future<List<World>> discoverWorlds({String? ownerDid, int limit = 50}) =>
      _requireGame().discover(ownerDid: ownerDid, limit: limit);

  /// Loads a specific World definition by AT URI directly from its owner's PDS.
  Future<World?> getWorld(String atUri) => _requireGame().getWorld(atUri);

  /// Returns `true` when [uri] carries a valid play link for this game.
  bool hasWorldLink(Uri uri) => _requireGame().hasWorldLink(uri);

  /// Resolves an incoming play link (`?world=<ownerDid>/<rkey>[#invite=…]`),
  /// verifies its record and invite hash on the owner's PDS, and returns a
  /// [World] carrying the invite secret for `connectRelay`, `connectPhysics`,
  /// `connectWasm`, or durable World State.
  Future<World> resolveWorldLink(Uri link) => _requireGame().resolve(link);

  /// Opens an anonymous reader independent of the AppView and player session.
  PublicRepository publicRepo(String did, {Uri? plcDirectory}) =>
      PublicRepository(
        did,
        plcDirectory: plcDirectory ?? _game?.plcDirectory,
        client: _game?._publicClient,
      );

  // ---- Design Mode (Player Agents & Harnesses) -----------------------------

  /// Registers the game's Design Mode stage, `<canvas>` capture hook, and MCP
  /// tools so players can pair their local AI harness.
  DesignModeController registerDesignMode({
    required String label,
    String instructions = '',
    String version = '1.0.0',
    Object? canvas,
    FutureOr<void> Function()? render,
    FutureOr<Uint8List> Function()? captureViewport,
    int maxCaptureWidth = 1280,
    FutureOr<void> Function()? onEnter,
    FutureOr<void> Function()? onExit,
    List<DesignTool> tools = const [],
    Uri? relayOrigin,
    void Function(String status)? onStatus,
    void Function(String agentName)? onAgentConnected,
    void Function()? onExpired,
  }) {
    final existing = _designMode;
    if (existing != null) unawaited(existing.exit());
    void Function(AgentPairing?)? showPairing;
    final relay = relayOrigin ?? _realtimeOrigin;
    final controller = DesignModeController(
      label: label,
      instructions: instructions,
      version: version,
      canvas: canvas,
      render: render,
      captureViewport: captureViewport,
      maxCaptureWidth: maxCaptureWidth,
      onEnter: onEnter,
      onExit: onExit,
      tools: tools,
      relayOrigin: relay,
      onStatus: onStatus,
      onAgentConnected: onAgentConnected,
      onExpired: onExpired,
      connectSocket: _agentSocketConnector ?? hostedDesignSocket(relay),
      onPairingChanged: (pairing) => showPairing?.call(pairing),
    );
    _designMode = controller;
    showPairing = connectHostedDesignMode(controller);
    return controller;
  }

  bool get inDesignMode => _designMode?.active ?? false;
  AgentPairing? get activeDesignPairing => _designMode?.pairing;

  /// Enters the registered Design Mode and starts a temporary MCP pairing.
  Future<AgentPairing> enterDesignMode() {
    final mode = _designMode;
    if (mode == null) {
      throw StateError('Call registerDesignMode() before enterDesignMode().');
    }
    return mode.enter();
  }

  /// Exits Design Mode and revokes the active MCP pairing immediately.
  Future<void> exitDesignMode() async {
    await _designMode?.exit();
  }

  static Uri _defaultPlayUrl(Uri realtimeOrigin, String gameUri) {
    final base = hostedPageUrl() ?? Uri.base;
    if (base.scheme == 'http' || base.scheme == 'https') {
      return Uri(
        scheme: base.scheme,
        host: base.host,
        port: base.hasPort ? base.port : null,
        path: base.path,
      );
    }
    final match = GameWorlds._catalog.firstMatch(gameUri);
    if (match != null) {
      final did = match[1]!;
      final publisher = did.startsWith('did:plc:') ? did.substring(8) : did;
      return realtimeOrigin.replace(
        path: '/g/$publisher/${match[2]}',
        query: null,
        fragment: null,
      );
    }
    return realtimeOrigin.replace(path: '/', query: null, fragment: null);
  }
}
