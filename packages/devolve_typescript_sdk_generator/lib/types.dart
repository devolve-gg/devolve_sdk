part of 'api.dart';

// A *Ref is a JavaScript wrapper created for the Dart class of the same name.
extension type DeviceAccountApiRef(JSObject _) implements JSObject {}
extension type DeviceAccountRef(JSObject _) implements JSObject {}
extension type DevolveApiRef(JSObject _) implements JSObject {}
extension type SessionFactoryRef(JSObject _) implements JSObject {}
extension type SessionRef(JSObject _) implements JSObject {}

// The npm generator exports the members directly from the shared Dart enums.
extension type WorldHosting(JSString _) implements JSString {}
extension type WorldStatus(JSString _) implements JSString {}
extension type BodyMotion(JSString _) implements JSString {}
extension type BodyControlKind(JSString _) implements JSString {}
extension type BodyShapeKind(JSString _) implements JSString {}
extension type ColliderShapeKind(JSString _) implements JSString {}
extension type CollisionKind(JSString _) implements JSString {}
extension type KinematicMotionKind(JSString _) implements JSString {}
extension type KinematicCurve(JSString _) implements JSString {}
extension type PhysicsSceneSourceKind(JSString _) implements JSString {}

extension type Vec3(JSArray<JSNumber> _) implements JSArray<JSNumber> {}
extension type Quat(JSArray<JSNumber> _) implements JSArray<JSNumber> {}

/// A validated world record body. Older worlds can omit hosting.
extension type WorldRecord(JSObject _) implements JSObject {
  external String get game;
  external bool get listed;
  external WorldHosting? get hosting;
  external WorldStatus get status;
  external int get capacity;
  external String get createdAt;
  external String? get expiresAt;
  external String? get inviteHash;
  external JSArray<JSString>? get allowedDids;
  external String? get label;
  external String? get endpoint;
  external JSAny? get config;
}

extension type BytesListener(JSFunction _) implements JSFunction {
  external void call(JSAny? receiver, JSUint8Array bytes);
}

extension type SessionEventListener(JSFunction _) implements JSFunction {
  external void call(JSAny? receiver, SessionEvent event);
}

extension type Unsubscribe(JSFunction _) implements JSFunction {
  external void call(JSAny? receiver);
}

extension type RefreshJoinToken(JSFunction _) implements JSFunction {
  external JSPromise<JSString?> call(JSAny? receiver);
}

extension type SocketFactory(JSFunction _) implements JSFunction {
  external web.WebSocket call(
    JSAny? receiver,
    String url,
    SocketOptions options,
  );
}

extension type SocketOptions(JSObject _) implements JSObject {
  external String? get origin;
}

/// Provide either the play URL or the node origin and world key.
extension type SessionOptions(JSObject _) implements JSObject {
  external String? get url;
  external String? get host;
  external String? get worldKey;
  external String? get joinToken;
  external String? get origin;
  external SocketFactory? get socketFactory;
  external int? get joinTimeoutMs;
  external RefreshJoinToken? get refreshJoinToken;
  external JSArray<JSString>? get allowedRealtimeOrigins;
}

class _Union {
  const _Union(this.variants);
  final List<Type> variants;
}

class _Discriminant {
  const _Discriminant(this.field, this.value);
  final String field;
  final String value;
}

@_Union([ReconnectingEvent, ReconnectedEvent, ClosedEvent])
extension type SessionEvent(JSObject _) implements JSObject {}

extension type ReconnectingEvent(JSObject _) implements JSObject {
  static const kind = 'reconnecting';
  external int get attempt;
}

extension type ReconnectedEvent(JSObject _) implements JSObject {
  static const kind = 'reconnected';
}

extension type ClosedEvent(JSObject _) implements JSObject {
  static const kind = 'closed';
  external CloseReason get reason;
  external String? get message;
}

extension type CloseReason(JSString _) implements JSString {
  static const leave = 'leave';
  static const evicted = 'evicted';
  static const error = 'error';
}

extension type RecoveryKeyPair(JSObject _) implements JSObject {
  external web.JsonWebKey get publicJwk;
  external web.JsonWebKey get privateJwk;
}

extension type StoredSession(JSObject _) implements JSObject {
  external String get token;
  external String get expiresAt;
}

extension type KeystoreEntry(JSObject _) implements JSObject {
  external String get did;
  external String get handle;
  external web.JsonWebKey get publicJwk;
  external web.JsonWebKey get privateJwk;
  external String get createdAt;
  external StoredSession? get session;
}

extension type KeystoreRef(JSObject _) implements JSObject {
  external JSPromise<KeystoreEntry?> load();
  external JSPromise<JSAny?> save(KeystoreEntry entry);
  external JSPromise<JSAny?> clear();
}

extension type KeystoreStorageRef(JSObject _) implements JSObject {
  external JSPromise<JSString?> get(String key);
  external JSPromise<JSAny?> set(String key, String value);
}

extension type KeystoreOptions(JSObject _) implements JSObject {
  external KeystoreStorageRef? get storage;
  external String? get passphrase;
  external String? get key;
}

extension type DeviceAccountOptions(JSObject _) implements JSObject {
  external String? get challengeToken;
  external String get host;
  external KeystoreRef? get keystore;
  external String? get passphrase;
}

extension type RecoverAccountOptions(JSObject _) implements JSObject {
  external String get host;
  external KeystoreRef get keystore;
}

extension type DeviceSessionOptions(JSObject _) implements SessionOptions {
  external String get worldKey;
}

extension type PlayerSessionRef(JSObject _) implements JSObject {}

extension type PublicRecordsRef(JSObject _) implements JSObject {}

extension type PlayerRecord(JSObject _) implements JSObject {
  external String get cid;
  external JSObject get value;
}

extension type SaveOptions(JSObject _) implements JSObject {
  external String? get expectedCid;
  external bool? get createOnly;
}

extension type AuthorizedFetch(JSFunction _) implements JSFunction {
  external JSPromise<web.Response> call(
    JSAny? receiver,
    String url,
    web.RequestInit init,
  );
}

extension type AuthorizedPlayerOptions(JSObject _) implements JSObject {
  external String get did;
  external String get pdsUrl;
  external AuthorizedFetch get fetch;
  external String? get handle;
  external String? get appViewSession;
}

extension type PublicRepositoryRef(JSObject _) implements JSObject {}
extension type PublicRecordReaderRef(JSObject _) implements JSObject {}

extension type RecordListener(JSFunction _) implements JSFunction {
  external void call(JSAny? receiver, PlayerRecord? record);
}

extension type RecordErrorListener(JSFunction _) implements JSFunction {
  external void call(JSAny? receiver, _JsError error);
}

extension type AtBlob(JSObject _) implements JSObject {
  static const $type = 'blob';
  external int get size;
  external String get mimeType;
  external AtBlobLink get ref;
}

extension type AtBlobLink(JSObject _) implements JSObject {
  external String get $link;
}

// ---- Phase 4: High-level Devolve, AuthenticatedUser, WorldConnection & Design Mode ----

extension type DevolveClientRef(JSObject _) implements JSObject {}
extension type AuthenticatedUserRef(JSObject _) implements JSObject {}
extension type WorldConnectionRef(JSObject _) implements JSObject {}
extension type DesignModeControllerRef(JSObject _) implements JSObject {}

extension type SignInHandler(JSFunction _) implements JSFunction {
  external JSPromise<PlayerSessionRef> call(JSAny? receiver, String handle);
}

extension type LinkAccountHandler(JSFunction _) implements JSFunction {
  external JSPromise<PlayerSessionRef> call(
    JSAny? receiver,
    String handle,
    String guestDid,
  );
}

extension type DevolveOptions(JSObject _) implements JSObject {
  external String? get game;
  external String? get gameUri;
  external String? get appView;
  external String? get realtimeOrigin;
  external String? get playUrl;
  external String? get gateway;
  external String? get plcDirectory;
  external String? get oauthClientId;
  external bool? get serverSideOAuth;
  external WorldHosting? get hosting;
  external KeystoreRef? get keystore;
  external String? get passphrase;
  external JSArray<JSString>? get allowedRealtimeOrigins;
  external WorldTicketProvider? get ticketProvider;
  external SignInHandler? get onSignIn;
  external LinkAccountHandler? get onLinkAccount;
}

extension type SignInGuestOptions(JSObject _) implements JSObject {
  external String? get challengeToken;
  external String? get handle;
}

extension type SignInOptions(JSObject _) implements JSObject {
  external String get handle;
}

extension type SignOutOptions(JSObject _) implements JSObject {
  external bool? get clearGuest;
}

extension type UpdateWorldOptions(JSObject _) implements JSObject {
  external String? get label;
  external bool? get clearLabel;
  external int? get capacity;
  external bool? get listed;
  external bool? get requireInvite;
  external bool? get rotateInvite;
  external JSArray<JSString>? get allowedDids;
  external bool? get clearAllowedDids;
  external WorldStatus? get status;
  external int? get lifetimeSeconds;
  external bool? get clearExpiry;
  external JSAny? get config;
  external bool? get clearConfig;
}

extension type ResumeWorldOptions(JSObject _) implements JSObject {
  external int? get lifetimeSeconds;
  external bool? get clearExpiry;
}

/// Represents an arbitrary JSON or Uint8List value returned across JS interop.
extension type _JsValue(JSAny _) implements JSAny {}

extension type RecordUpdater(JSFunction _) implements JSFunction {
  external _JsValue? call(JSAny? receiver, JSObject? current);
}

extension type LinkAccountOptions(JSObject _) implements JSObject {
  external String get handle;
  external JSArray<JSString>? get migrateCollections;
  external JSArray<JSString>? get collections;
  external bool? get deleteSource;
  external PlayerSessionRef? get targetSession;
}

extension type WorldMessage(JSObject _) implements JSObject {
  external String get senderDid;
  external JSAny? get message;
  external bool get isDirect;
}

extension type WorldMessageListener(JSFunction _) implements JSFunction {
  external void call(JSAny? receiver, WorldMessage event);
}

extension type PeerDidListener(JSFunction _) implements JSFunction {
  external void call(JSAny? receiver, String did);
}

extension type DesignToolHandler(JSFunction _) implements JSFunction {
  external JSAny? call(JSAny? receiver, JSObject args);
}

extension type DesignToolDef(JSObject _) implements JSObject {
  external String get description;
  external JSObject? get inputSchema;
  external DesignToolHandler get handler;
}

extension type DesignHook(JSFunction _) implements JSFunction {
  external JSAny? call(JSAny? receiver);
}

extension type DesignStatusListener(JSFunction _) implements JSFunction {
  external void call(JSAny? receiver, String status);
}

extension type DesignVoidListener(JSFunction _) implements JSFunction {
  external void call(JSAny? receiver);
}

extension type DesignToolsMap(JSObject _) implements JSObject {}

extension type DesignModeOptions(JSObject _) implements JSObject {
  external String get label;
  external String? get instructions;
  external String? get version;
  external web.HTMLCanvasElement? get canvas;
  external DesignHook? get render;
  external DesignHook? get captureViewport;
  external int? get maxCaptureWidth;
  external DesignHook? get onEnter;
  external DesignHook? get onExit;
  external DesignToolsMap? get tools;
  external String? get relayOrigin;
  external DesignStatusListener? get onStatus;
  external DesignStatusListener? get onAgentConnected;
  external DesignVoidListener? get onExpired;
}

extension type AgentPairing(JSObject _) implements JSObject {
  external String get endpoint;
  external String get bearer;
  external String get id;
  external String get prompt;
  external String get claudeCommand;
  external String get codexCommand;
  external String get mcpConfigJson;
}

extension type PhysicsWorldConnectionRef(JSObject _) implements JSObject {}
extension type PhysicsBodiesMap(JSObject _) implements JSObject {}
extension type PhysicsPrefabsMap(JSObject _) implements JSObject {}

extension type PhysicsBodyPose(JSObject _) implements JSObject {
  external Vec3 get position;
  external Quat get rotation;
}

extension type PhysicsCollisionEvent(JSObject _) implements JSObject {
  external String get bodyA;
  external String get bodyB;
  external CollisionKind get kind;
  external bool get isTrigger;
}

extension type PhysicsSnapshot(JSObject _) implements JSObject {
  external int get tick;
  external int get serverTimeMs;
  external JSArray<JSString> get participants;
  external PhysicsSceneSource? get scene;
  external PhysicsBodiesMap get bodies;
  external JSArray<PhysicsCollisionEvent> get collisions;
}

extension type LoadSceneOptions(JSObject _) implements JSObject {
  external bool? get reload;
}

extension type PhysicsSceneListener(JSFunction _) implements JSFunction {
  external void call(JSAny? receiver, PhysicsSceneSource scene);
}

@_Discriminant('kind', 'PhysicsSceneSourceKind.Asset')
extension type AssetPhysicsScene(JSObject _) implements JSObject {
  external String get path;
}

@_Discriminant('kind', 'PhysicsSceneSourceKind.Blob')
extension type BlobPhysicsScene(JSObject _) implements JSObject {
  external String get did;
  external String get cid;
}

@_Union([AssetPhysicsScene, BlobPhysicsScene])
extension type PhysicsSceneSource(JSObject _) implements JSObject {}

@_Discriminant('kind', 'BodyControlKind.None')
extension type NoBodyControl(JSObject _) implements JSObject {}

@_Discriminant('kind', 'BodyControlKind.Anyone')
extension type SharedBodyControl(JSObject _) implements JSObject {}

@_Discriminant('kind', 'BodyControlKind.Player')
extension type PlayerBodyControl(JSObject _) implements JSObject {
  external String get did;
}

@_Union([NoBodyControl, SharedBodyControl, PlayerBodyControl])
extension type BodyControl(JSObject _) implements JSObject {}

extension type CustomBodyRules(JSObject _) implements JSObject {
  external int get maxPerPlayer;
  external double? get minExtent;
  external double? get maxExtent;
  external double? get minMass;
  external double? get maxMass;
  external double? get maxSpeed;
  external double? get maxForce;
  external double? get maxImpulse;
}

@_Discriminant('kind', 'BodyShapeKind.Sphere')
extension type PhysicsSphereShape(JSObject _) implements JSObject {
  external double get radius;
}

@_Discriminant('kind', 'BodyShapeKind.Box')
extension type PhysicsBoxShape(JSObject _) implements JSObject {
  external Vec3 get halfExtents;
}

@_Discriminant('kind', 'BodyShapeKind.Capsule')
extension type PhysicsCapsuleShape(JSObject _) implements JSObject {
  external double get radius;
  external double get height;
}

@_Discriminant('kind', 'BodyShapeKind.Convex')
extension type PhysicsConvexShape(JSObject _) implements JSObject {
  external JSFloat32Array get vertices;
  external JSUint32Array? get indices;
}

@_Union([
  PhysicsSphereShape,
  PhysicsBoxShape,
  PhysicsCapsuleShape,
  PhysicsConvexShape,
])
extension type PhysicsBodyShape(JSObject _) implements JSObject {}

extension type PhysicsPrefab(JSObject _) implements JSObject {
  external PhysicsBodyShape get shape;
  external BodyMotion? get motion;
  external double? get mass;
  external double? get restitution;
  external double? get friction;
  external bool? get lockRotation;
  external double? get maxSpeed;
  external double? get maxForce;
  external double? get maxImpulse;
  external int? get maxPerPlayer;
}

@_Discriminant('kind', 'KinematicMotionKind.Linear')
extension type LinearKinematicMotion(JSObject _) implements JSObject {
  external Vec3 get offset;
  external double get period;
  external double? get phase;
  external KinematicCurve? get curve;
}

@_Discriminant('kind', 'KinematicMotionKind.Spin')
extension type SpinKinematicMotion(JSObject _) implements JSObject {
  external Vec3 get axis;
  external double get period;
  external Vec3? get pivot;
  external double? get phase;
}

@_Discriminant('kind', 'KinematicMotionKind.Pendulum')
extension type PendulumKinematicMotion(JSObject _) implements JSObject {
  external Vec3 get pivot;
  external Vec3 get axis;
  external double get maxAngle;
  external double get period;
  external double? get phase;
}

@_Union([LinearKinematicMotion, SpinKinematicMotion, PendulumKinematicMotion])
extension type KinematicMotion(JSObject _) implements JSObject {}

extension type PhysicsKinematic(JSObject _) implements JSObject {
  external String get id;
  external PhysicsBodyShape get shape;
  external Vec3 get position;
  external Quat? get rotation;
  external KinematicMotion get motion;
  external double? get friction;
  external double? get restitution;
  external CollisionKind? get collision;
}

@_Discriminant('kind', 'ColliderShapeKind.Box')
extension type PhysicsStaticBox(JSObject _) implements JSObject {
  external String get id;
  external Vec3 get center;
  external Vec3 get halfExtents;
  external CollisionKind? get collision;
  external double? get friction;
  external double? get restitution;
}

@_Discriminant('kind', 'ColliderShapeKind.Sphere')
extension type PhysicsStaticSphere(JSObject _) implements JSObject {
  external String get id;
  external Vec3 get center;
  external double get radius;
  external CollisionKind? get collision;
  external double? get friction;
  external double? get restitution;
}

@_Discriminant('kind', 'ColliderShapeKind.Capsule')
extension type PhysicsStaticCapsule(JSObject _) implements JSObject {
  external String get id;
  external Vec3 get base;
  external Vec3 get top;
  external double get radius;
  external CollisionKind? get collision;
  external double? get friction;
  external double? get restitution;
}

@_Discriminant('kind', 'ColliderShapeKind.Trimesh')
extension type PhysicsStaticTrimesh(JSObject _) implements JSObject {
  external String get id;
  external JSFloat32Array get vertices;
  external JSUint32Array get indices;
  external Vec3? get position;
  external CollisionKind? get collision;
  external double? get friction;
  external double? get restitution;
}

@_Discriminant('kind', 'ColliderShapeKind.Convex')
extension type PhysicsStaticConvex(JSObject _) implements JSObject {
  external String get id;
  external JSFloat32Array get vertices;
  external JSUint32Array? get indices;
  external Vec3? get position;
  external CollisionKind? get collision;
  external double? get friction;
  external double? get restitution;
}

@_Union([
  PhysicsStaticBox,
  PhysicsStaticSphere,
  PhysicsStaticCapsule,
  PhysicsStaticTrimesh,
  PhysicsStaticConvex,
])
extension type PhysicsStaticCollider(JSObject _) implements JSObject {}

extension type PhysicsHeightfieldOptions(JSObject _) implements JSObject {
  external int get cellsX;
  external int get cellsZ;
  external double get cellSize;
  external JSFloat32Array get heights;
  external double? get friction;
  external double? get restitution;
}

extension type PhysicsSceneBody(JSObject _) implements JSObject {
  external String get id;
  external PhysicsBodyShape get shape;
  external Vec3 get position;
  external double? get mass;
  external double? get restitution;
  external double? get friction;
  external bool? get lockRotation;
  external BodyControl? get control;
  external double? get maxSpeed;
  external double? get maxForce;
  external double? get maxImpulse;
  external Vec3? get velocity;
  external Vec3? get impulse;
  external bool? get despawnOnLeave;
}

extension type PhysicsScene(JSObject _) implements JSObject {
  external Vec3? get gravity;
  external CustomBodyRules? get customBodies;
  external PhysicsPrefabsMap? get prefabs;
  external JSArray<PhysicsStaticCollider>? get colliders;
  external JSArray<PhysicsKinematic>? get kinematics;
  external PhysicsHeightfieldOptions? get heightfield;
  external JSArray<PhysicsSceneBody>? get bodies;
}

extension type PhysicsBodyOptions(JSObject _) implements JSObject {
  external String get id;
  external PhysicsBodyShape get shape;
  external Vec3 get position;
  external Quat? get rotation;
  external double? get mass;
  external double? get restitution;
  external double? get friction;
  external bool? get lockRotation;
  external double? get maxSpeed;
  external double? get maxForce;
  external double? get maxImpulse;
  external Vec3? get velocity;
  external Vec3? get impulse;
}

extension type PhysicsSpawnPrefabOptions(JSObject _) implements JSObject {
  external String get id;
  external Vec3 get position;
  external Quat? get rotation;
  external Vec3? get velocity;
  external Vec3? get impulse;
}

extension type PhysicsSnapshotListener(JSFunction _) implements JSFunction {
  external void call(JSAny? receiver, PhysicsSnapshot snapshot);
}

extension type PhysicsCollisionListener(JSFunction _) implements JSFunction {
  external void call(JSAny? receiver, PhysicsCollisionEvent event);
}
