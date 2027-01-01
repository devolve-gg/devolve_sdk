part of 'api.dart';

extension type WorldRef(JSObject _) implements JSObject {}
extension type WorldDirectoryRef(JSObject _) implements JSObject {}
extension type GameWorldsRef(JSObject _) implements JSObject {}

extension type WorldTicketProvider(JSFunction _) implements JSFunction {
  external JSPromise<JSString> call(
    JSAny? receiver,
    String hostDid,
    String rkey,
  );
}

/// Use the canonical game URL and a trusted realtime origin from game configuration.
extension type WorldOptions(JSObject _) implements JSObject {
  external String get game;
  external String get playUrl;
  external String get appView;
  external WorldHosting get hosting;
  external String get realtimeOrigin;
  external String? get gateway;
  external String? get plcDirectory;
  external WorldTicketProvider? get ticketProvider;
}

extension type CreateWorldOptions(JSObject _) implements JSObject {
  external bool? get listed;
  external bool? get requireInvite;
  external int get capacity;
  external int? get lifetimeSeconds;
  external String? get label;
  external JSArray<JSString>? get allowedDids;
  external JSAny? get config;
  external JSAny? get init;
}

extension type DiscoverWorldOptions(JSObject _) implements JSObject {
  external String? get ownerDid;
  external String? get hostDid;
  external int? get limit;
}

T _worldEnum<T extends lf.WorldValue>(List<T> values, JSString raw) =>
    values.firstWhere(
      (v) => v.wireValue == raw.toDart,
      orElse: () => throw const FormatException('Invalid world option'),
    );

lf.GameWorlds _worlds(
  WorldOptions options, {
  Future<String> Function(lf.WorldId)? deviceTicket,
}) {
  try {
    final hosting = _worldEnum(lf.WorldHosting.values, options.hosting);
    final provider = options.ticketProvider;
    return lf.Devolve.node(
      options.appView,
      allowedRealtimeOrigins: [options.realtimeOrigin],
    ).worlds.forGame(
      gameUri: options.game,
      playUrl: Uri.parse(options.playUrl),
      hosting: hosting,
      realtimeOrigin: Uri.parse(options.realtimeOrigin),
      gateway: options.gateway == null ? null : Uri.parse(options.gateway!),
      plcDirectory: options.plcDirectory == null
          ? null
          : Uri.parse(options.plcDirectory!),
      ticketProvider: provider != null
          ? (id) async =>
                (await provider.call(null, id.hostDid, id.rkey).toDart).toDart
          : hosting == lf.WorldHosting.managed
          ? deviceTicket
          : null,
    );
  } catch (error) {
    throw _jsError(error);
  }
}

WorldRef _worldRef(lf.World world) {
  final ref = WorldRef(createJSInteropWrapper(World(world)));
  _worldRegistry.set(ref, world.toExternalReference);
  return ref;
}

JSPromise<SessionRef> _worldSession(Future<lf.WorldClient> Function() join) =>
    _promise(() async {
      final session = Session(await join());
      return SessionRef(createJSInteropWrapper(session));
    });

@JSExport()
class WorldDirectory {
  WorldDirectory(this._client);
  final lf.GameWorlds _client;

  JSPromise<JSString?> get authorityDid =>
      _promise(() async => (await _client.authorityDid)?.toJS);

  JSPromise<JSArray<WorldRef>> discover([DiscoverWorldOptions? options]) =>
      _promise(() async {
        final worlds = await _client.discover(
          ownerDid: options?.ownerDid ?? options?.hostDid,
          limit: options?.limit ?? 50,
        );
        return worlds.map(_worldRef).toList().toJS;
      });

  JSPromise<SessionRef> join(String link) =>
      _worldSession(() => _client.join(Uri.parse(link)));
}

@JSExport()
class GameWorlds extends WorldDirectory {
  GameWorlds(super.client, this._player);
  final Future<lf.PlayerSession> Function() _player;

  JSPromise<WorldRef> create(CreateWorldOptions options) => _promise(() async {
    final seconds = options.lifetimeSeconds;
    final world = await _client.create(
      player: await _player(),
      listed: options.listed ?? false,
      requireInvite: options.requireInvite ?? false,
      capacity: options.capacity,
      lifetime: seconds == null ? null : Duration(seconds: seconds),
      label: options.label,
      allowedDids: options.allowedDids?.toDart
          .map((did) => did.toDart)
          .toList(),
      config: _fromJsValue(options.config),
      init: _fromJsValue(options.init),
    );
    return _worldRef(world);
  });
}

@JSExport()
class World {
  World(this._world);
  final lf.World _world;
  String get ownerDid => _world.ownerDid;
  String get hostDid => _world.id.hostDid;
  String get rkey => _world.id.rkey;
  String get uri => _world.id.atUri;
  String? get label => _world.label;
  int get capacity => _world.capacity;
  bool get listed => _world.listed;
  WorldStatus get status => WorldStatus(_world.status.wireValue.toJS);
  String get createdAt => _world.createdAt.toIso8601String();
  String? get expiresAt => _world.expiresAt?.toIso8601String();
  _JsValue? get config => _toJsValue(_world.config);
  String get recordKey => _world.recordKey;
  WorldRecord get record => WorldRecord(_jsObject(_world.record.toJson()));

  /// Shareable URL for opening this World (`?world=<ownerDid>/<rkey>`, plus
  /// `#invite=<secret>` when invite-gated).
  String createPlayLink() => _world.createPlayLink().toString();

  /// Alias for [createPlayLink].
  String createInvite() => _world.createPlayLink().toString();

  JSPromise<SessionRef> join() => _worldSession(_world.join);
}
