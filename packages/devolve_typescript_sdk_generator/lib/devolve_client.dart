part of 'api.dart';

// WeakMap registries mapping JS wrapper objects back to their Dart instances
// without leaking memory or exposing internal handles to JavaScript callers.
@JS('WeakMap')
extension type _JsWeakMap<T extends Object>._(JSObject _) implements JSObject {
  external factory _JsWeakMap();
  external void set(JSObject key, ExternalDartReference<T> value);
  external ExternalDartReference<T>? get(JSObject key);
}

final _worldRegistry = _JsWeakMap<lf.World>();
final _playerSessionRegistry = _JsWeakMap<lf.PlayerSession>();

lf.World _unwrapWorld(WorldRef ref) {
  final raw = _worldRegistry.get(ref);
  if (raw == null) {
    throw ArgumentError('Expected a World created or loaded by Devolve');
  }
  return raw.toDartObject;
}

lf.PlayerSession _unwrapPlayerSession(PlayerSessionRef ref) {
  final raw = _playerSessionRegistry.get(ref);
  if (raw == null) {
    throw ArgumentError(
      'Expected a PlayerSession from Devolve.authorizedPlayer',
    );
  }
  return raw.toDartObject;
}

/// Configured game SDK instance created via `new Devolve({ game: 'at://...' })`.
@JSExport()
class DevolveClient {
  DevolveClient(this._sdk);
  final lf.Devolve _sdk;

  String get gameUri => _sdk.gameUri!;
  String get publisherDid => _sdk.publisherDid;
  String get gameScope => _sdk.gameScope;
  late final WorldDirectoryRef _game = WorldDirectoryRef(
    createJSInteropWrapper(WorldDirectory(_sdk.game)),
  );
  WorldDirectoryRef get game => _game;
  JSPromise<JSString?> get authorityDid =>
      _promise(() async => (await _sdk.authorityDid)?.toJS);
  bool get inDesignMode => _sdk.inDesignMode;

  AgentPairing? get activeDesignPairing {
    final pairing = _sdk.activeDesignPairing;
    return pairing == null ? null : _agentPairing(pairing);
  }

  JSPromise<AuthenticatedUserRef> signInAsGuest([
    SignInGuestOptions? options,
  ]) => _promise(
    () async => _userRef(
      await _sdk.signInAsGuest(
        handle: options?.handle,
        challengeToken: options?.challengeToken,
      ),
    ),
  );

  JSPromise<AuthenticatedUserRef> ensureGuest([SignInGuestOptions? options]) =>
      signInAsGuest(options);

  JSPromise<AuthenticatedUserRef> signIn(SignInOptions options) =>
      _promise(() async => _userRef(await _sdk.signIn(handle: options.handle)));

  JSPromise<AuthenticatedUserRef?> currentUser() => _promise(() async {
    final user = await _sdk.currentUser();
    return user == null ? null : _userRef(user);
  });

  AuthenticatedUserRef attachSession(PlayerSessionRef session) =>
      _userRef(_sdk.attachSession(_unwrapPlayerSession(session)));

  JSPromise<JSAny?> signOut([SignOutOptions? options]) => _promise(() async {
    await _sdk.signOut(clearGuest: options?.clearGuest ?? false);
    return null;
  });

  JSPromise<JSArray<WorldRef>> discoverWorlds([
    DiscoverWorldOptions? options,
  ]) => _promise(() async {
    final worlds = await _sdk.discoverWorlds(
      ownerDid: options?.ownerDid ?? options?.hostDid,
      limit: options?.limit ?? 50,
    );
    return worlds.map(_worldRef).toList().toJS;
  });

  JSPromise<WorldRef?> getWorld(String atUri) => _promise(() async {
    final world = await _sdk.getWorld(atUri);
    return world == null ? null : _worldRef(world);
  });

  bool hasWorldLink(String url) {
    final parsed = Uri.tryParse(url);
    return parsed != null && _sdk.hasWorldLink(parsed);
  }

  JSPromise<WorldRef> resolveWorldLink(String url) => _promise(() async {
    final world = await _sdk.resolveWorldLink(Uri.parse(url));
    return _worldRef(world);
  });

  PublicRepositoryRef publicRepo(String did, [String? plcDirectory]) =>
      PublicRepositoryRef(
        createJSInteropWrapper(
          PublicRepository(
            _sdk.publicRepo(
              did,
              plcDirectory: plcDirectory == null
                  ? null
                  : Uri.parse(plcDirectory),
            ),
          ),
        ),
      );

  DesignModeControllerRef registerDesignMode(DesignModeOptions options) =>
      _registerDesignMode(_sdk, options);

  JSPromise<AgentPairing> enterDesignMode() =>
      _promise(() async => _agentPairing(await _sdk.enterDesignMode()));

  JSPromise<JSAny?> exitDesignMode() => _promise(() async {
    await _sdk.exitDesignMode();
    return null;
  });
}

AuthenticatedUserRef _userRef(lf.AuthenticatedUser user) =>
    AuthenticatedUserRef(createJSInteropWrapper(AuthenticatedUser(user)));

/// The local signed-in player (guest or permanent AT Protocol account).
@JSExport()
class AuthenticatedUser {
  AuthenticatedUser(this._user);
  final lf.AuthenticatedUser _user;

  String get did => _user.did;
  String? get handle => _user.handle;
  bool get isGuest => _user.isGuest;

  // ---- Worlds & Lifecycle --------------------------------------------------

  JSPromise<WorldRef> createWorld(CreateWorldOptions options) =>
      _promise(() async {
        final seconds = options.lifetimeSeconds;
        final world = await _user.createWorld(
          capacity: options.capacity,
          listed: options.listed ?? false,
          requireInvite: options.requireInvite ?? false,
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

  JSPromise<WorldRef> updateWorld(WorldRef world, UpdateWorldOptions options) =>
      _promise(() async {
        final seconds = options.lifetimeSeconds;
        final rawStatus = options.status;
        final updated = await _user.updateWorld(
          _unwrapWorld(world),
          label: options.label,
          clearLabel: options.clearLabel ?? false,
          capacity: options.capacity,
          listed: options.listed,
          requireInvite: options.requireInvite,
          rotateInvite: options.rotateInvite ?? false,
          allowedDids: options.allowedDids?.toDart
              .map((did) => did.toDart)
              .toList(),
          clearAllowedDids: options.clearAllowedDids ?? false,
          status: rawStatus == null
              ? null
              : _worldEnum(lf.WorldStatus.values, rawStatus),
          lifetime: seconds == null ? null : Duration(seconds: seconds),
          clearExpiry: options.clearExpiry ?? false,
          config: _fromJsValue(options.config),
          clearConfig: options.clearConfig ?? false,
        );
        return _worldRef(updated);
      });

  JSPromise<WorldRef> pauseWorld(WorldRef world) => _promise(
    () async => _worldRef(await _user.pauseWorld(_unwrapWorld(world))),
  );

  JSPromise<WorldRef> resumeWorld(
    WorldRef world, [
    ResumeWorldOptions? options,
  ]) => _promise(() async {
    final seconds = options?.lifetimeSeconds;
    final resumed = await _user.resumeWorld(
      _unwrapWorld(world),
      lifetime: seconds == null ? null : Duration(seconds: seconds),
      clearExpiry: options?.clearExpiry ?? false,
    );
    return _worldRef(resumed);
  });

  JSPromise<JSAny?> deleteWorld(WorldRef world) => _promise(() async {
    await _user.deleteWorld(_unwrapWorld(world));
    return null;
  });

  JSPromise<WorldConnectionRef> connectRelay(WorldRef world) => _promise(
    () async {
      final connection = await _user.connectRelay<Object?>(_unwrapWorld(world));
      return WorldConnectionRef(
        createJSInteropWrapper(WorldConnection(connection)),
      );
    },
  );

  JSPromise<PhysicsWorldConnectionRef> connectPhysics(WorldRef world) =>
      _promise(() async {
        final connection = await _user.connectPhysics(_unwrapWorld(world));
        return PhysicsWorldConnectionRef(
          createJSInteropWrapper(PhysicsWorldConnection(connection)),
        );
      });

  JSPromise<SessionRef> connectWasm(WorldRef world) => _promise(() async {
    final client = await _user.connectWasm(_unwrapWorld(world));
    return SessionRef(createJSInteropWrapper(Session(client)));
  });

  // ---- Player Content ------------------------------------------------------

  JSPromise<AtBlob> uploadBlob(JSUint8Array bytes, String mimeType) =>
      _promise(() async {
        final blob = await _user.uploadBlob(bytes.toDart, mimeType: mimeType);
        return AtBlob(_jsObject(blob.toJson()));
      });

  JSPromise<BlobPhysicsScene> uploadPhysicsScene(PhysicsScene scene) =>
      _promise(() async {
        final uploaded = await _user.uploadPhysicsScene(
          _jsToPhysicsScene(scene),
        );
        return BlobPhysicsScene(_jsObject(uploaded.toJson()));
      });

  JSPromise<JSString> setRecord(
    String collection,
    String key,
    JSObject value, [
    SaveOptions? options,
  ]) => _promise(
    () async => (await _user.setRecord(
      collection,
      key,
      _map(value),
      expectedCid: options?.expectedCid,
      createOnly: options?.createOnly ?? false,
    )).toJS,
  );

  JSPromise<PlayerRecord?> getRecord(String collection, String key) =>
      _promise(() async => _record(await _user.getRecord(collection, key)));

  JSPromise<PlayerRecord> updateRecord(
    String collection,
    String key,
    RecordUpdater updater,
  ) => _promise(() async {
    final updated = await _user.updateRecord(collection, key, (current) async {
      final raw = await _awaitJs(
        updater.call(null, current == null ? null : _jsObject(current)),
      );
      if (raw == null || !raw.isA<JSObject>()) {
        throw ArgumentError('updateRecord callback must return a JSON object');
      }
      return _map(raw as JSObject);
    });
    return _record(updated)!;
  });

  JSPromise<JSAny?> deleteRecord(
    String collection,
    String key, [
    String? expectedCid,
  ]) => _promise(() async {
    await _user.deleteRecord(collection, key, expectedCid: expectedCid);
    return null;
  });

  // ---- Account Linking -----------------------------------------------------

  JSPromise<AuthenticatedUserRef> linkAccount(LinkAccountOptions options) =>
      _promise(() async {
        final rawCols = options.migrateCollections ?? options.collections;
        final targetRef = options.targetSession;
        final permanent = await _user.linkAccount(
          handle: options.handle,
          migrateCollections: rawCols?.toDart.map((s) => s.toDart).toList(),
          deleteSource: options.deleteSource ?? true,
          targetSession: targetRef == null
              ? null
              : _unwrapPlayerSession(targetRef),
        );
        return _userRef(permanent);
      });
}

/// Live stateless stock-relay connection returned by `user.connectRelay(world)`.
@JSExport()
class WorldConnection {
  WorldConnection(this._connection) {
    _msgSub = _connection.onMessage.listen((event) {
      final jsEvent = WorldMessage(
        _jsObject({
          'senderDid': event.senderDid,
          'message': event.message,
          'isDirect': event.isDirect,
        }),
      );
      for (final listener in _messageListeners.toList()) {
        _notify(() => listener.call(null, jsEvent));
      }
    });
    _joinSub = _connection.onJoin.listen((did) {
      for (final listener in _joinListeners.toList()) {
        _notify(() => listener.call(null, did));
      }
    });
    _leaveSub = _connection.onLeave.listen((did) {
      for (final listener in _leaveListeners.toList()) {
        _notify(() => listener.call(null, did));
      }
    });
  }

  final lf.WorldConnection<Object?> _connection;
  late final StreamSubscription<lf.WorldMessage<Object?>> _msgSub;
  late final StreamSubscription<String> _joinSub;
  late final StreamSubscription<String> _leaveSub;

  final _messageListeners = <WorldMessageListener>{};
  final _joinListeners = <PeerDidListener>{};
  final _leaveListeners = <PeerDidListener>{};

  WorldRef get world => _worldRef(_connection.world);
  bool get connected => _connection.connected;
  bool get closed => _connection.closed;
  JSArray<JSString> get participants =>
      _connection.participants.map((d) => d.toJS).toList().toJS;

  Unsubscribe onMessage(WorldMessageListener listener) =>
      _subscribe(_messageListeners, listener);

  Unsubscribe onJoin(PeerDidListener listener) =>
      _subscribe(_joinListeners, listener);

  Unsubscribe onLeave(PeerDidListener listener) =>
      _subscribe(_leaveListeners, listener);

  JSPromise<JSAny?> broadcast(JSAny? message) => _promise(() async {
    await _connection.broadcast(_fromJsValue(message));
    return null;
  });

  JSPromise<JSAny?> sendTo(String targetDid, JSAny? message) =>
      _promise(() async {
        await _connection.sendTo(targetDid, _fromJsValue(message));
        return null;
      });

  JSPromise<JSAny?> leave() => _promise(() async {
    await _msgSub.cancel();
    await _joinSub.cancel();
    await _leaveSub.cancel();
    await _connection.leave();
    return null;
  });
}

/// Live managed 20 Hz 3D physics connection returned by `user.connectPhysics(world)`.
@JSExport()
class PhysicsWorldConnection {
  PhysicsWorldConnection(this._connection) {
    _snapSub = _connection.onSnapshot.listen((snap) {
      final jsSnap = PhysicsSnapshot(
        _jsObject({
          'tick': snap.tick,
          'serverTimeMs': snap.serverTimeMs,
          'participants': snap.participants,
          if (snap.scene != null) 'scene': snap.scene!.toJson(),
          'bodies': {
            for (final entry in snap.bodies.entries)
              entry.key: entry.value.toJson(),
          },
          'collisions': [for (final c in snap.collisions) c.toJson()],
        }),
      );
      for (final listener in _snapListeners.toList()) {
        _notify(() => listener.call(null, jsSnap));
      }
    });
    var skipInitial = _connection.scene != null;
    _sceneSub = _connection.onScene.listen((scene) {
      if (skipInitial) {
        skipInitial = false;
        return;
      }
      final jsScene = PhysicsSceneSource(_jsObject(scene.toJson()));
      for (final listener in _sceneListeners.toList()) {
        _notify(() => listener.call(null, jsScene));
      }
    });
    _collisionSub = _connection.onCollision.listen((event) {
      final jsEvent = PhysicsCollisionEvent(_jsObject(event.toJson()));
      for (final listener in _collisionListeners.toList()) {
        _notify(() => listener.call(null, jsEvent));
      }
    });
    _joinSub = _connection.onJoin.listen((did) {
      for (final listener in _joinListeners.toList()) {
        _notify(() => listener.call(null, did));
      }
    });
    _leaveSub = _connection.onLeave.listen((did) {
      for (final listener in _leaveListeners.toList()) {
        _notify(() => listener.call(null, did));
      }
    });
  }

  final lf.PhysicsWorldConnection _connection;
  late final StreamSubscription<lf.PhysicsSnapshot> _snapSub;
  late final StreamSubscription<lf.PhysicsSceneSource> _sceneSub;
  late final StreamSubscription<lf.PhysicsCollisionEvent> _collisionSub;
  late final StreamSubscription<String> _joinSub;
  late final StreamSubscription<String> _leaveSub;

  final _snapListeners = <PhysicsSnapshotListener>{};
  final _sceneListeners = <PhysicsSceneListener>{};
  final _collisionListeners = <PhysicsCollisionListener>{};
  final _joinListeners = <PeerDidListener>{};
  final _leaveListeners = <PeerDidListener>{};

  WorldRef get world => _worldRef(_connection.world);
  bool get connected => _connection.connected;
  bool get closed => _connection.closed;
  JSArray<JSString> get participants =>
      _connection.participants.map((d) => d.toJS).toList().toJS;
  PhysicsSceneSource? get scene {
    final current = _connection.scene;
    return current == null
        ? null
        : PhysicsSceneSource(_jsObject(current.toJson()));
  }

  JSPromise<JSAny?> addBody(PhysicsBodyOptions options) => _promise(() async {
    await _connection.addBody(
      id: options.id,
      shape: _jsToBodyShape(options.shape),
      position: _vec3(options.position, 'position'),
      rotation: options.rotation == null
          ? null
          : _quat(options.rotation!, 'rotation'),
      mass: options.mass ?? 1.0,
      restitution: options.restitution ?? 0.3,
      friction: options.friction ?? 0.5,
      lockRotation: options.lockRotation ?? false,
      maxSpeed: options.maxSpeed,
      maxForce: options.maxForce,
      maxImpulse: options.maxImpulse,
      velocity: options.velocity == null
          ? null
          : _vec3(options.velocity!, 'velocity'),
      impulse: options.impulse == null
          ? null
          : _vec3(options.impulse!, 'impulse'),
    );
    return null;
  });

  JSPromise<JSAny?> spawnPrefab(
    String prefab,
    PhysicsSpawnPrefabOptions options,
  ) => _promise(() async {
    await _connection.spawnPrefab(
      prefab,
      id: options.id,
      position: _vec3(options.position, 'position'),
      rotation: options.rotation == null
          ? null
          : _quat(options.rotation!, 'rotation'),
      velocity: options.velocity == null
          ? null
          : _vec3(options.velocity!, 'velocity'),
      impulse: options.impulse == null
          ? null
          : _vec3(options.impulse!, 'impulse'),
    );
    return null;
  });

  JSPromise<JSAny?> loadScene(
    PhysicsSceneSource scene, [
    LoadSceneOptions? options,
  ]) => _promise(() async {
    await _connection.loadScene(
      lf.PhysicsSceneSource.fromJson(_map(scene)),
      reload: options?.reload ?? false,
    );
    return null;
  });

  JSPromise<JSAny?> setForce(String id, Vec3 force) => _promise(() async {
    await _connection.setForce(id, _vec3(force, 'force'));
    return null;
  });

  JSPromise<JSAny?> clearForce(String id) => _promise(() async {
    await _connection.clearForce(id);
    return null;
  });

  JSPromise<JSAny?> applyImpulse(String id, Vec3 impulse) => _promise(() async {
    await _connection.applyImpulse(id, _vec3(impulse, 'impulse'));
    return null;
  });

  JSPromise<JSAny?> removeBody(String id) => _promise(() async {
    await _connection.removeBody(id);
    return null;
  });

  static lf.Quat _quat(JSArray<JSNumber> arr, String name) {
    final list = arr.toDart;
    if (list.length != 4) {
      throw ArgumentError('$name must be a 4-element numeric tuple');
    }
    return lf.Quat(
      list[0].toDartDouble,
      list[1].toDartDouble,
      list[2].toDartDouble,
      list[3].toDartDouble,
    ).normalized(name);
  }

  static lf.Vec3 _vec3(JSArray<JSNumber> arr, String name) {
    final list = arr.toDart;
    if (list.length != 3) {
      throw ArgumentError('$name must be a 3-element numeric tuple');
    }
    final v = lf.Vec3(
      list[0].toDartDouble,
      list[1].toDartDouble,
      list[2].toDartDouble,
    );
    v.requireFinite(name);
    return v;
  }

  PhysicsBodiesMap sampleBodies() {
    final bodies = _connection.sampleBodies();
    return PhysicsBodiesMap(
      _jsObject({
        for (final entry in bodies.entries) entry.key: entry.value.toJson(),
      }),
    );
  }

  Unsubscribe onSnapshot(PhysicsSnapshotListener listener) =>
      _subscribe(_snapListeners, listener);

  Unsubscribe onScene(PhysicsSceneListener listener) {
    final off = _subscribe(_sceneListeners, listener);
    final current = _connection.scene;
    if (current != null && !_connection.closed) {
      final jsScene = PhysicsSceneSource(_jsObject(current.toJson()));
      scheduleMicrotask(() {
        if (_sceneListeners.contains(listener) && !_connection.closed) {
          _notify(() => listener.call(null, jsScene));
        }
      });
    }
    return off;
  }

  Unsubscribe onCollision(PhysicsCollisionListener listener) =>
      _subscribe(_collisionListeners, listener);

  Unsubscribe onJoin(PeerDidListener listener) =>
      _subscribe(_joinListeners, listener);

  Unsubscribe onLeave(PeerDidListener listener) =>
      _subscribe(_leaveListeners, listener);

  JSPromise<JSAny?> leave() => _promise(() async {
    await _snapSub.cancel();
    await _sceneSub.cancel();
    await _collisionSub.cancel();
    await _joinSub.cancel();
    await _leaveSub.cancel();
    await _connection.leave();
    return null;
  });
}

lf.Devolve _newDevolveClient(DevolveOptions options) {
  final rawGame = options.game ?? options.gameUri;
  if (rawGame == null || rawGame.isEmpty) {
    throw ArgumentError('Devolve options require a "game" catalog AT URI');
  }
  // The CDN provides per-game localStorage to the sandbox, where IndexedDB
  // is unavailable. Use the Dart SDK's hosted guest store by default.
  final keystore =
      options.keystore ??
      (_inHostedFrame && options.passphrase == null
          ? null
          : _Module().openKeystore(
              KeystoreOptions(_jsObject({'passphrase': ?options.passphrase})),
            ));
  final rawHosting = options.hosting;
  final provider = options.ticketProvider;
  final signInCb = options.onSignIn;
  final linkCb = options.onLinkAccount;
  final origins = options.allowedRealtimeOrigins?.toDart
      .map((s) => s.toDart)
      .toList();

  return lf.Devolve(
    game: rawGame,
    appView: options.appView == null ? null : Uri.parse(options.appView!),
    realtimeOrigin: options.realtimeOrigin == null
        ? null
        : Uri.parse(options.realtimeOrigin!),
    playUrl: options.playUrl == null ? null : Uri.parse(options.playUrl!),
    gateway: options.gateway == null ? null : Uri.parse(options.gateway!),
    plcDirectory: options.plcDirectory == null
        ? null
        : Uri.parse(options.plcDirectory!),
    oauthClientId: options.oauthClientId == null
        ? null
        : Uri.parse(options.oauthClientId!),
    serverSideOAuth: options.serverSideOAuth ?? false,
    hosting: rawHosting == null
        ? lf.WorldHosting.managed
        : _worldEnum(lf.WorldHosting.values, rawHosting),
    accountStore: keystore == null ? null : _GuestKeystore(keystore),
    allowedRealtimeOrigins: origins ?? const [],
    ticketProvider: provider == null
        ? null
        : (id) async =>
              (await provider.call(null, id.hostDid, id.rkey).toDart).toDart,
    onSignIn: signInCb == null
        ? null
        : ({required String handle}) async {
            final ref = await signInCb.call(null, handle).toDart;
            return _unwrapPlayerSession(ref);
          },
    onLinkAccount: linkCb == null
        ? null
        : ({
            required String handle,
            required lf.GuestPlayerSession guest,
          }) async {
            final ref = await linkCb.call(null, handle, guest.did).toDart;
            return _unwrapPlayerSession(ref);
          },
  );
}

Future<JSAny?> _awaitJs(JSAny? value) async {
  if (value != null && value.isA<JSPromise>()) {
    return await (value as JSPromise<JSAny?>).toDart;
  }
  return value;
}

Object? _fromJsValue(JSAny? value) {
  if (value == null || value.isUndefinedOrNull) return null;
  if (value.isA<JSUint8Array>()) return (value as JSUint8Array).toDart;
  final encoded = _jsonStringify(value);
  return jsonDecode(encoded);
}

_JsValue? _toJsValue(Object? value) {
  if (value == null) return null;
  if (value is Uint8List) return _JsValue(value.toJS);
  final parsed = _jsonParseAny(jsonEncode(value));
  return parsed == null ? null : _JsValue(parsed);
}

@JS('JSON.parse')
external JSAny? _jsonParseAny(String text);

JSArray<JSNumber> _vec3ToJs(lf.Vec3 v) =>
    <JSNumber>[v.x.toJS, v.y.toJS, v.z.toJS].toJS;

lf.Vec3 _jsVec3(JSAny? raw, String name) {
  if (raw == null || !raw.isA<JSArray>()) {
    throw FormatException('$name must be a 3-element Vec3 array');
  }
  return PhysicsWorldConnection._vec3(raw as JSArray<JSNumber>, name);
}

JSArray<JSNumber> _quatToJs(lf.Quat q) =>
    <JSNumber>[q.x.toJS, q.y.toJS, q.z.toJS, q.w.toJS].toJS;

lf.Quat _jsQuat(JSAny? raw, String name) {
  if (raw == null || !raw.isA<JSArray>()) {
    throw FormatException('$name must be a 4-element Quat array');
  }
  return PhysicsWorldConnection._quat(raw as JSArray<JSNumber>, name);
}

String _jsString(JSAny? raw, String name) {
  if (raw == null || !raw.isA<JSString>()) {
    throw FormatException('$name must be a string');
  }
  return (raw as JSString).toDart;
}

double _jsDouble(JSAny? raw, String name) {
  if (raw == null || !raw.isA<JSNumber>()) {
    throw FormatException('$name must be a number');
  }
  final v = (raw as JSNumber).toDartDouble;
  if (!v.isFinite) throw FormatException('$name must be finite');
  return v;
}

double? _jsOptDouble(JSAny? raw, String name) =>
    raw == null || raw.isUndefinedOrNull ? null : _jsDouble(raw, name);

int _jsInt(JSAny? raw, String name) {
  if (raw == null || !raw.isA<JSNumber>()) {
    throw FormatException('$name must be an integer');
  }
  final v = (raw as JSNumber).toDartDouble;
  if (!v.isFinite || v != v.truncateToDouble()) {
    throw FormatException('$name must be an integer');
  }
  return v.toInt();
}

int? _jsOptInt(JSAny? raw, String name) =>
    raw == null || raw.isUndefinedOrNull ? null : _jsInt(raw, name);

bool _jsBool(JSAny? raw, String name, {bool fallback = false}) {
  if (raw == null || raw.isUndefinedOrNull) return fallback;
  if (!raw.isA<JSBoolean>()) throw FormatException('$name must be a boolean');
  return (raw as JSBoolean).toDart;
}

Float32List _jsFloat32(JSAny? raw, String name) {
  if (raw != null && raw.isA<JSFloat32Array>()) {
    return (raw as JSFloat32Array).toDart;
  }
  throw FormatException('$name must be a Float32Array');
}

Uint32List _jsUint32(JSAny? raw, String name) {
  if (raw != null && raw.isA<JSUint32Array>()) {
    return (raw as JSUint32Array).toDart;
  }
  throw FormatException('$name must be a Uint32Array');
}

Uint32List? _jsOptUint32(JSAny? raw, String name) =>
    raw == null || raw.isUndefinedOrNull ? null : _jsUint32(raw, name);

T _jsEnum<T extends lf.WorldValue>(List<T> values, JSAny? raw, String name) =>
    _worldEnum(values, _jsString(raw, name).toJS);

lf.PhysicsBodyShape _jsToBodyShape(JSObject raw) {
  final kind = _jsEnum(lf.BodyShapeKind.values, raw['kind'], 'shape.kind');
  final shape = switch (kind) {
    lf.BodyShapeKind.sphere => lf.SphereShape(
      radius: _jsDouble(raw['radius'], 'SphereShape.radius'),
    ),
    lf.BodyShapeKind.box => lf.BoxShape(
      halfExtents: _jsVec3(raw['halfExtents'], 'BoxShape.halfExtents'),
    ),
    lf.BodyShapeKind.capsule => lf.CapsuleShape(
      radius: _jsDouble(raw['radius'], 'CapsuleShape.radius'),
      height: _jsDouble(raw['height'], 'CapsuleShape.height'),
    ),
    lf.BodyShapeKind.convex => lf.ConvexShape(
      vertices: _jsFloat32(raw['vertices'], 'ConvexShape.vertices'),
      indices: _jsOptUint32(raw['indices'], 'ConvexShape.indices'),
    ),
  };
  shape.validate();
  return shape;
}

JSObject _bodyShapeToJs(lf.PhysicsBodyShape shape) {
  final out = JSObject();
  out['kind'] = shape.kind.wireValue.toJS;
  switch (shape) {
    case lf.SphereShape(:final radius):
      out['radius'] = radius.toJS;
    case lf.BoxShape(:final halfExtents):
      out['halfExtents'] = _vec3ToJs(halfExtents);
    case lf.CapsuleShape(:final radius, :final height):
      out['radius'] = radius.toJS;
      out['height'] = height.toJS;
    case lf.ConvexShape(:final vertices, :final indices):
      out['vertices'] = vertices.toJS;
      if (indices != null) out['indices'] = indices.toJS;
  }
  return out;
}

lf.BodyControl _jsToBodyControl(JSAny? raw) {
  if (raw == null || raw.isUndefinedOrNull) return const lf.BodyControl.none();
  if (!raw.isA<JSObject>()) {
    throw const FormatException('BodyControl must be an object');
  }
  final obj = raw as JSObject;
  final kind = _jsEnum(lf.BodyControlKind.values, obj['kind'], 'control.kind');
  final control = switch (kind) {
    lf.BodyControlKind.none => const lf.NoBodyControl(),
    lf.BodyControlKind.anyone => const lf.SharedBodyControl(),
    lf.BodyControlKind.player => lf.PlayerBodyControl(
      _jsString(obj['did'], 'PlayerBodyControl.did'),
    ),
  };
  control.validate();
  return control;
}

JSObject _bodyControlToJs(lf.BodyControl control) {
  final out = JSObject();
  out['kind'] = control.kind.wireValue.toJS;
  if (control case lf.PlayerBodyControl(:final did)) {
    out['did'] = did.toJS;
  }
  return out;
}

lf.PhysicsStaticCollider _jsToStaticCollider(JSAny? raw) {
  if (raw == null || !raw.isA<JSObject>()) {
    throw const FormatException('Static collider must be an object');
  }
  final obj = raw as JSObject;
  final id = _jsString(obj['id'], 'collider.id');
  final kind = _jsEnum(
    lf.ColliderShapeKind.values,
    obj['kind'],
    'collider.kind',
  );
  final rawCollision = obj['collision'];
  final collision = rawCollision == null || rawCollision.isUndefinedOrNull
      ? lf.CollisionKind.contact
      : _jsEnum(lf.CollisionKind.values, rawCollision, 'collider.collision');
  final friction = _jsOptDouble(obj['friction'], 'collider.friction') ?? 0.5;
  final restitution =
      _jsOptDouble(obj['restitution'], 'collider.restitution') ?? 0.3;
  final collider = switch (kind) {
    lf.ColliderShapeKind.box => lf.StaticBox(
      id: id,
      center: _jsVec3(obj['center'], 'StaticBox.center'),
      halfExtents: _jsVec3(obj['halfExtents'], 'StaticBox.halfExtents'),
      collision: collision,
      friction: friction,
      restitution: restitution,
    ),
    lf.ColliderShapeKind.sphere => lf.StaticSphere(
      id: id,
      center: _jsVec3(obj['center'], 'StaticSphere.center'),
      radius: _jsDouble(obj['radius'], 'StaticSphere.radius'),
      collision: collision,
      friction: friction,
      restitution: restitution,
    ),
    lf.ColliderShapeKind.capsule => lf.StaticCapsule(
      id: id,
      base: _jsVec3(obj['base'], 'StaticCapsule.base'),
      top: _jsVec3(obj['top'], 'StaticCapsule.top'),
      radius: _jsDouble(obj['radius'], 'StaticCapsule.radius'),
      collision: collision,
      friction: friction,
      restitution: restitution,
    ),
    lf.ColliderShapeKind.trimesh => lf.StaticTrimesh(
      id: id,
      vertices: _jsFloat32(obj['vertices'], 'StaticTrimesh.vertices'),
      indices: _jsUint32(obj['indices'], 'StaticTrimesh.indices'),
      position: obj['position'] == null || obj['position']!.isUndefinedOrNull
          ? lf.Vec3.zero
          : _jsVec3(obj['position'], 'StaticTrimesh.position'),
      collision: collision,
      friction: friction,
      restitution: restitution,
    ),
    lf.ColliderShapeKind.convex => lf.StaticConvex(
      id: id,
      vertices: _jsFloat32(obj['vertices'], 'StaticConvex.vertices'),
      indices: _jsOptUint32(obj['indices'], 'StaticConvex.indices'),
      position: obj['position'] == null || obj['position']!.isUndefinedOrNull
          ? lf.Vec3.zero
          : _jsVec3(obj['position'], 'StaticConvex.position'),
      collision: collision,
      friction: friction,
      restitution: restitution,
    ),
  };
  collider.validate();
  return collider;
}

JSObject _staticColliderToJs(lf.PhysicsStaticCollider c) {
  final out = JSObject();
  out['kind'] = c.kind.wireValue.toJS;
  out['id'] = c.id.toJS;
  out['collision'] = c.collision.wireValue.toJS;
  out['friction'] = c.friction.toJS;
  out['restitution'] = c.restitution.toJS;
  switch (c) {
    case lf.StaticBox(:final center, :final halfExtents):
      out['center'] = _vec3ToJs(center);
      out['halfExtents'] = _vec3ToJs(halfExtents);
    case lf.StaticSphere(:final center, :final radius):
      out['center'] = _vec3ToJs(center);
      out['radius'] = radius.toJS;
    case lf.StaticCapsule(:final base, :final top, :final radius):
      out['base'] = _vec3ToJs(base);
      out['top'] = _vec3ToJs(top);
      out['radius'] = radius.toJS;
    case lf.StaticTrimesh(:final vertices, :final indices, :final position):
      out['vertices'] = vertices.toJS;
      out['indices'] = indices.toJS;
      if (position != lf.Vec3.zero) out['position'] = _vec3ToJs(position);
    case lf.StaticConvex(:final vertices, :final indices, :final position):
      out['vertices'] = vertices.toJS;
      if (indices != null) out['indices'] = indices.toJS;
      if (position != lf.Vec3.zero) out['position'] = _vec3ToJs(position);
  }
  return out;
}

lf.PhysicsScene _jsToPhysicsScene(PhysicsScene raw) {
  final rawGravity = raw['gravity'];
  final gravity = rawGravity == null || rawGravity.isUndefinedOrNull
      ? lf.Vec3.earthGravity
      : _jsVec3(rawGravity, 'PhysicsScene.gravity');

  final rawRules = raw['customBodies'];
  final customBodies = rawRules == null || rawRules.isUndefinedOrNull
      ? lf.CustomBodyRules.disabled
      : () {
          if (!rawRules.isA<JSObject>()) {
            throw const FormatException('customBodies must be an object');
          }
          final obj = rawRules as JSObject;
          return lf.CustomBodyRules(
            maxPerPlayer: _jsInt(
              obj['maxPerPlayer'],
              'customBodies.maxPerPlayer',
            ),
            minExtent:
                _jsOptDouble(obj['minExtent'], 'customBodies.minExtent') ?? 0.1,
            maxExtent:
                _jsOptDouble(obj['maxExtent'], 'customBodies.maxExtent') ?? 2.5,
            minMass:
                _jsOptDouble(obj['minMass'], 'customBodies.minMass') ?? 1.0,
            maxMass:
                _jsOptDouble(obj['maxMass'], 'customBodies.maxMass') ?? 500.0,
            maxSpeed:
                _jsOptDouble(obj['maxSpeed'], 'customBodies.maxSpeed') ?? 25.0,
            maxForce:
                _jsOptDouble(obj['maxForce'], 'customBodies.maxForce') ??
                2000.0,
            maxImpulse:
                _jsOptDouble(obj['maxImpulse'], 'customBodies.maxImpulse') ??
                500.0,
          );
        }();

  final prefabs = <String, lf.PhysicsPrefab>{};
  final rawPrefabs = raw['prefabs'];
  if (rawPrefabs != null && !rawPrefabs.isUndefinedOrNull) {
    if (!rawPrefabs.isA<JSObject>()) {
      throw const FormatException('prefabs must be an object');
    }
    final obj = rawPrefabs as JSObject;
    for (final keyJs in _objectKeys(obj).toDart) {
      final key = keyJs.toDart;
      final entry = obj[key];
      if (entry == null || !entry.isA<JSObject>()) {
        throw FormatException('prefabs.$key must be an object');
      }
      final p = entry as JSObject;
      final shapeRaw = p['shape'];
      if (shapeRaw == null || !shapeRaw.isA<JSObject>()) {
        throw FormatException('prefabs.$key.shape must be an object');
      }
      final motionRaw = p['motion'];
      final motion = motionRaw == null || motionRaw.isUndefinedOrNull
          ? lf.BodyMotion.dynamic
          : _jsEnum(lf.BodyMotion.values, motionRaw, 'prefabs.$key.motion');
      prefabs[key] = lf.PhysicsPrefab(
        shape: _jsToBodyShape(shapeRaw as JSObject),
        motion: motion,
        mass: _jsOptDouble(p['mass'], 'prefabs.$key.mass') ?? 1.0,
        restitution:
            _jsOptDouble(p['restitution'], 'prefabs.$key.restitution') ?? 0.3,
        friction: _jsOptDouble(p['friction'], 'prefabs.$key.friction') ?? 0.5,
        lockRotation: _jsBool(p['lockRotation'], 'prefabs.$key.lockRotation'),
        maxSpeed: _jsOptDouble(p['maxSpeed'], 'prefabs.$key.maxSpeed') ?? 25.0,
        maxForce:
            _jsOptDouble(p['maxForce'], 'prefabs.$key.maxForce') ?? 2000.0,
        maxImpulse:
            _jsOptDouble(p['maxImpulse'], 'prefabs.$key.maxImpulse') ?? 500.0,
        maxPerPlayer:
            _jsOptInt(p['maxPerPlayer'], 'prefabs.$key.maxPerPlayer') ?? 1,
      );
    }
  }

  final colliders = <lf.PhysicsStaticCollider>[];
  final rawColliders = raw['colliders'];
  if (rawColliders != null && !rawColliders.isUndefinedOrNull) {
    if (!rawColliders.isA<JSArray>()) {
      throw const FormatException('colliders must be an array');
    }
    for (final item in (rawColliders as JSArray).toDart) {
      colliders.add(_jsToStaticCollider(item));
    }
  }

  final kinematics = <lf.PhysicsKinematic>[];
  final rawKinematics = raw['kinematics'];
  if (rawKinematics != null && !rawKinematics.isUndefinedOrNull) {
    if (!rawKinematics.isA<JSArray>()) {
      throw const FormatException('kinematics must be an array');
    }
    for (final item in (rawKinematics as JSArray).toDart) {
      if (item == null || !item.isA<JSObject>()) {
        throw const FormatException('kinematic entry must be an object');
      }
      final k = item as JSObject;
      final shapeRaw = k['shape'];
      if (shapeRaw == null || !shapeRaw.isA<JSObject>()) {
        throw const FormatException('kinematic.shape must be an object');
      }
      final mRaw = k['motion'];
      if (mRaw == null || !mRaw.isA<JSObject>()) {
        throw const FormatException('kinematic.motion must be an object');
      }
      final mObj = mRaw as JSObject;
      final mKind = _jsEnum(
        lf.KinematicMotionKind.values,
        mObj['kind'],
        'kinematic.motion.kind',
      );
      final motion = switch (mKind) {
        lf.KinematicMotionKind.linear => lf.LinearKinematicMotion(
          offset: _jsVec3(mObj['offset'], 'kinematic.motion.offset'),
          period: _jsDouble(mObj['period'], 'kinematic.motion.period'),
          phase: _jsOptDouble(mObj['phase'], 'kinematic.motion.phase') ?? 0.0,
          curve: mObj['curve'] == null || mObj['curve']!.isUndefinedOrNull
              ? lf.KinematicCurve.sine
              : _jsEnum(
                  lf.KinematicCurve.values,
                  mObj['curve'],
                  'kinematic.motion.curve',
                ),
        ),
        lf.KinematicMotionKind.spin => lf.SpinKinematicMotion(
          axis: _jsVec3(mObj['axis'], 'kinematic.motion.axis'),
          period: _jsDouble(mObj['period'], 'kinematic.motion.period'),
          pivot: mObj['pivot'] == null || mObj['pivot']!.isUndefinedOrNull
              ? null
              : _jsVec3(mObj['pivot'], 'kinematic.motion.pivot'),
          phase: _jsOptDouble(mObj['phase'], 'kinematic.motion.phase') ?? 0.0,
        ),
        lf.KinematicMotionKind.pendulum => lf.PendulumKinematicMotion(
          pivot: _jsVec3(mObj['pivot'], 'kinematic.motion.pivot'),
          axis: _jsVec3(mObj['axis'], 'kinematic.motion.axis'),
          maxAngle: _jsDouble(mObj['maxAngle'], 'kinematic.motion.maxAngle'),
          period: _jsDouble(mObj['period'], 'kinematic.motion.period'),
          phase: _jsOptDouble(mObj['phase'], 'kinematic.motion.phase') ?? 0.0,
        ),
      };
      final rawCollision = k['collision'];
      kinematics.add(
        lf.PhysicsKinematic(
          id: _jsString(k['id'], 'kinematic.id'),
          shape: _jsToBodyShape(shapeRaw as JSObject),
          position: _jsVec3(k['position'], 'kinematic.position'),
          rotation: k['rotation'] == null || k['rotation']!.isUndefinedOrNull
              ? lf.Quat.identity
              : _jsQuat(k['rotation'], 'kinematic.rotation'),
          motion: motion,
          friction: _jsOptDouble(k['friction'], 'kinematic.friction') ?? 0.5,
          restitution:
              _jsOptDouble(k['restitution'], 'kinematic.restitution') ?? 0.3,
          collision: rawCollision == null || rawCollision.isUndefinedOrNull
              ? lf.CollisionKind.contact
              : _jsEnum(
                  lf.CollisionKind.values,
                  rawCollision,
                  'kinematic.collision',
                ),
        ),
      );
    }
  }

  final rawHf = raw['heightfield'];
  final heightfield = rawHf == null || rawHf.isUndefinedOrNull
      ? null
      : () {
          if (!rawHf.isA<JSObject>()) {
            throw const FormatException('heightfield must be an object');
          }
          final hf = rawHf as JSObject;
          return lf.PhysicsHeightfield(
            cellsX: _jsInt(hf['cellsX'], 'heightfield.cellsX'),
            cellsZ: _jsInt(hf['cellsZ'], 'heightfield.cellsZ'),
            cellSize: _jsDouble(hf['cellSize'], 'heightfield.cellSize'),
            heights: _jsFloat32(hf['heights'], 'heightfield.heights'),
            friction:
                _jsOptDouble(hf['friction'], 'heightfield.friction') ?? 0.5,
            restitution:
                _jsOptDouble(hf['restitution'], 'heightfield.restitution') ??
                0.3,
          );
        }();

  final bodies = <lf.PhysicsBody>[];
  final rawBodies = raw['bodies'];
  if (rawBodies != null && !rawBodies.isUndefinedOrNull) {
    if (!rawBodies.isA<JSArray>()) {
      throw const FormatException('bodies must be an array');
    }
    for (final item in (rawBodies as JSArray).toDart) {
      if (item == null || !item.isA<JSObject>()) {
        throw const FormatException('body entry must be an object');
      }
      final b = item as JSObject;
      final shapeRaw = b['shape'];
      if (shapeRaw == null || !shapeRaw.isA<JSObject>()) {
        throw const FormatException('body.shape must be an object');
      }
      bodies.add(
        lf.PhysicsBody(
          id: _jsString(b['id'], 'body.id'),
          shape: _jsToBodyShape(shapeRaw as JSObject),
          position: _jsVec3(b['position'], 'body.position'),
          mass: _jsOptDouble(b['mass'], 'body.mass') ?? 1.0,
          restitution:
              _jsOptDouble(b['restitution'], 'body.restitution') ?? 0.3,
          friction: _jsOptDouble(b['friction'], 'body.friction') ?? 0.5,
          lockRotation: _jsBool(b['lockRotation'], 'body.lockRotation'),
          control: _jsToBodyControl(b['control']),
          maxSpeed: _jsOptDouble(b['maxSpeed'], 'body.maxSpeed'),
          maxForce: _jsOptDouble(b['maxForce'], 'body.maxForce'),
          maxImpulse: _jsOptDouble(b['maxImpulse'], 'body.maxImpulse'),
          velocity: b['velocity'] == null || b['velocity']!.isUndefinedOrNull
              ? null
              : _jsVec3(b['velocity'], 'body.velocity'),
          impulse: b['impulse'] == null || b['impulse']!.isUndefinedOrNull
              ? null
              : _jsVec3(b['impulse'], 'body.impulse'),
          despawnOnLeave: _jsBool(b['despawnOnLeave'], 'body.despawnOnLeave'),
        ),
      );
    }
  }

  final scene = lf.PhysicsScene(
    gravity: gravity,
    customBodies: customBodies,
    prefabs: prefabs,
    colliders: colliders,
    kinematics: kinematics,
    heightfield: heightfield,
    bodies: bodies,
  );
  scene.validate();
  return scene;
}

PhysicsScene _physicsSceneToJs(lf.PhysicsScene scene) {
  final out = JSObject();
  out['gravity'] = _vec3ToJs(scene.gravity);

  final rules = JSObject();
  rules['maxPerPlayer'] = scene.customBodies.maxPerPlayer.toJS;
  rules['minExtent'] = scene.customBodies.minExtent.toJS;
  rules['maxExtent'] = scene.customBodies.maxExtent.toJS;
  rules['minMass'] = scene.customBodies.minMass.toJS;
  rules['maxMass'] = scene.customBodies.maxMass.toJS;
  rules['maxSpeed'] = scene.customBodies.maxSpeed.toJS;
  rules['maxForce'] = scene.customBodies.maxForce.toJS;
  rules['maxImpulse'] = scene.customBodies.maxImpulse.toJS;
  out['customBodies'] = rules;

  if (scene.prefabs.isNotEmpty) {
    final prefabsObj = JSObject();
    for (final entry in scene.prefabs.entries) {
      final p = entry.value;
      final pObj = JSObject();
      pObj['shape'] = _bodyShapeToJs(p.shape);
      pObj['motion'] = p.motion.wireValue.toJS;
      pObj['mass'] = p.mass.toJS;
      pObj['restitution'] = p.restitution.toJS;
      pObj['friction'] = p.friction.toJS;
      pObj['lockRotation'] = p.lockRotation.toJS;
      pObj['maxSpeed'] = p.maxSpeed.toJS;
      pObj['maxForce'] = p.maxForce.toJS;
      pObj['maxImpulse'] = p.maxImpulse.toJS;
      pObj['maxPerPlayer'] = p.maxPerPlayer.toJS;
      prefabsObj[entry.key] = pObj;
    }
    out['prefabs'] = prefabsObj;
  }

  if (scene.colliders.isNotEmpty) {
    out['colliders'] = <JSObject>[
      for (final c in scene.colliders) _staticColliderToJs(c),
    ].toJS;
  }

  if (scene.kinematics.isNotEmpty) {
    out['kinematics'] = <JSObject>[
      for (final k in scene.kinematics)
        () {
          final kObj = JSObject();
          kObj['id'] = k.id.toJS;
          kObj['shape'] = _bodyShapeToJs(k.shape);
          kObj['position'] = _vec3ToJs(k.position);
          if (k.rotation != lf.Quat.identity) {
            kObj['rotation'] = _quatToJs(k.rotation);
          }
          final mObj = JSObject();
          switch (k.motion) {
            case lf.LinearKinematicMotion(
              :final offset,
              :final period,
              :final phase,
              :final curve,
            ):
              mObj['kind'] = lf.KinematicMotionKind.linear.wireValue.toJS;
              mObj['offset'] = _vec3ToJs(offset);
              mObj['period'] = period.toJS;
              mObj['phase'] = phase.toJS;
              mObj['curve'] = curve.wireValue.toJS;
            case lf.SpinKinematicMotion(
              :final axis,
              :final period,
              :final pivot,
              :final phase,
            ):
              mObj['kind'] = lf.KinematicMotionKind.spin.wireValue.toJS;
              mObj['axis'] = _vec3ToJs(axis);
              mObj['period'] = period.toJS;
              if (pivot != null) mObj['pivot'] = _vec3ToJs(pivot);
              mObj['phase'] = phase.toJS;
            case lf.PendulumKinematicMotion(
              :final pivot,
              :final axis,
              :final maxAngle,
              :final period,
              :final phase,
            ):
              mObj['kind'] = lf.KinematicMotionKind.pendulum.wireValue.toJS;
              mObj['pivot'] = _vec3ToJs(pivot);
              mObj['axis'] = _vec3ToJs(axis);
              mObj['maxAngle'] = maxAngle.toJS;
              mObj['period'] = period.toJS;
              mObj['phase'] = phase.toJS;
          }
          kObj['motion'] = mObj;
          kObj['friction'] = k.friction.toJS;
          kObj['restitution'] = k.restitution.toJS;
          kObj['collision'] = k.collision.wireValue.toJS;
          return kObj;
        }(),
    ].toJS;
  }

  if (scene.heightfield != null) {
    final hf = scene.heightfield!;
    final hfObj = JSObject();
    hfObj['cellsX'] = hf.cellsX.toJS;
    hfObj['cellsZ'] = hf.cellsZ.toJS;
    hfObj['cellSize'] = hf.cellSize.toJS;
    hfObj['heights'] = hf.heights.toJS;
    hfObj['friction'] = hf.friction.toJS;
    hfObj['restitution'] = hf.restitution.toJS;
    out['heightfield'] = hfObj;
  }

  if (scene.bodies.isNotEmpty) {
    out['bodies'] = <JSObject>[
      for (final b in scene.bodies)
        () {
          final bObj = JSObject();
          bObj['id'] = b.id.toJS;
          bObj['shape'] = _bodyShapeToJs(b.shape);
          bObj['position'] = _vec3ToJs(b.position);
          bObj['mass'] = b.mass.toJS;
          bObj['restitution'] = b.restitution.toJS;
          bObj['friction'] = b.friction.toJS;
          bObj['lockRotation'] = b.lockRotation.toJS;
          bObj['control'] = _bodyControlToJs(b.control);
          if (b.maxSpeed != null) bObj['maxSpeed'] = b.maxSpeed!.toJS;
          if (b.maxForce != null) bObj['maxForce'] = b.maxForce!.toJS;
          if (b.maxImpulse != null) bObj['maxImpulse'] = b.maxImpulse!.toJS;
          if (b.velocity != null) bObj['velocity'] = _vec3ToJs(b.velocity!);
          if (b.impulse != null) bObj['impulse'] = _vec3ToJs(b.impulse!);
          bObj['despawnOnLeave'] = b.despawnOnLeave.toJS;
          return bObj;
        }(),
    ].toJS;
  }

  return PhysicsScene(out);
}
