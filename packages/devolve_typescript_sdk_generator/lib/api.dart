// AGPL-3.0-only with the client SDK additional permission in the repository LICENSE.

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:devolve_core/devolve_core.dart' as lf;
// ignore: implementation_imports
import 'package:devolve_realtime/browser_socket.dart' as web_socket;
import 'package:web/web.dart' as web;
import 'package:http/http.dart' as http;

part 'identity.dart';
part 'records.dart';
part 'worlds.dart';
part 'devolve_client.dart';
part 'design_mode.dart';
part 'session.dart';
part 'storage.dart';
part 'types.dart';

@JS('__devolveModule')
external set _module(JSObject value);

void main() => _module = createJSInteropWrapper(_Module());

/// The npm exports. The build reads these signatures to emit the ESM names
/// and their TypeScript declarations.
@JSExport()
class _Module {
  late final DevolveApiRef _devolve = DevolveApiRef(
    createJSInteropWrapper(DevolveApi(this)),
  );
  late final SessionFactoryRef _session = SessionFactoryRef(
    createJSInteropWrapper(SessionFactory()),
  );
  late final DeviceAccountApiRef _accounts = DeviceAccountApiRef(
    createJSInteropWrapper(DeviceAccountApi()),
  );

  DevolveApiRef get Devolve => _devolve;

  DevolveClientRef newDevolve(DevolveOptions options) {
    try {
      return DevolveClientRef(
        createJSInteropWrapper(DevolveClient(_newDevolveClient(options))),
      );
    } catch (error) {
      throw _jsError(error);
    }
  }

  SessionFactoryRef get Session => _session;
  bool completePlayerOAuthCallback() => lf.completePlayerOAuthCallback();
  DeviceAccountApiRef get deviceAccount => _accounts;
  /// Validates an AT Protocol blob reference from unknown JSON.
  AtBlob parseBlob(JSAny? value) {
    try {
      return AtBlob(_jsObject(lf.parseBlob(value.dartify()).toJson()));
    } catch (error) {
      throw _jsError(error);
    }
  }

  String get PHYSICS_SCENE_MIME_TYPE => lf.physicsSceneMimeType;

  /// Validate and serialize a world without publishing it.
  JSObject encodeWorldRecord(WorldRecord world) => _worldRecord(world);

  /// Validate a public gg.devolve.world record before using its fields.
  WorldRecord decodeWorldRecord(JSObject value) =>
      WorldRecord(_worldRecord(value));

  /// Validate and encode a typed PhysicsScene into `.dphys` binary bytes.
  JSUint8Array encodePhysicsScene(PhysicsScene scene) {
    try {
      return _jsToPhysicsScene(scene).toBytes().toJS;
    } catch (error) {
      throw _jsError(error);
    }
  }

  /// Validate and decode `.dphys` binary bytes into a typed PhysicsScene.
  PhysicsScene decodePhysicsScene(JSUint8Array bytes) {
    try {
      return _physicsSceneToJs(lf.PhysicsScene.fromBytes(bytes.toDart));
    } catch (error) {
      throw _jsError(error);
    }
  }

  JSObject _worldRecord(JSObject value) {
    try {
      return _jsObject(lf.WorldRecordData.fromJson(_map(value)).toJson());
    } on FormatException catch (error) {
      throw _jsError(error);
    }
  }

  JSPromise<RecoveryKeyPair> generateRecoveryKeyPair() => _promise(() async {
    final keys = lf.Es256KeyPair.generate();
    return RecoveryKeyPair(
      _jsObject({'publicJwk': keys.publicJwk, 'privateJwk': keys.privateJwk}),
    );
  });

  JSPromise<JSString> signRecoveryAssertion(
    web.JsonWebKey privateJwk,
    String did,
    String nonce, [
    String? audience,
    String? purpose,
  ]) => _promise(
    () async => lf.Es256KeyPair.fromPrivateJwk(_map(privateJwk))
        .signAssertion(
          did: did,
          nonce: nonce,
          now: DateTime.now(),
          audience: audience,
          purpose: purpose,
        )
        .toJS,
  );

  KeystoreStorageRef memoryStorage() => _storageRef(_MemoryStorage());

  KeystoreStorageRef? indexedDbStorage([String? dbName]) =>
      _canUseIndexedDb ? _storageRef(_IndexedDbStorage(dbName)) : null;

  KeystoreRef openKeystore([KeystoreOptions? options]) {
    final storage =
        options?.storage ??
        (_inHostedFrame && options?.passphrase != null
            ? _storageRef(_HostedStorage())
            : indexedDbStorage() ?? memoryStorage());
    return KeystoreRef(
      createJSInteropWrapper(
        _EncryptedKeystore(
          storage,
          options?.key ?? 'device-account',
          options?.passphrase,
        ),
      ),
    );
  }
}

@JSExport()
class DevolveApi {
  DevolveApi(this._api);
  final _Module _api;

  JSPromise<SessionRef> join(SessionOptions options) =>
      _promise(() => _join(options));

  /// Browse and join worlds without a PDS write session.
  WorldDirectoryRef worlds(WorldOptions options) => WorldDirectoryRef(
    createJSInteropWrapper(WorldDirectory(_worlds(options))),
  );

  /// Opens a read-only public repository by DID. No player sign-in is required.
  PublicRepositoryRef publicRepo(String did, [String? plcDirectory]) =>
      PublicRepositoryRef(
        createJSInteropWrapper(
          PublicRepository(
            lf.PublicRepository(
              did,
              plcDirectory: plcDirectory == null
                  ? null
                  : Uri.parse(plcDirectory),
            ),
          ),
        ),
      );

  /// Adapts an existing OAuth session for use by the player SDK.
  PlayerSessionRef authorizedPlayer(AuthorizedPlayerOptions options) {
    final session = lf.PlayerSession.authorized(
      did: options.did,
      handle: options.handle,
      pdsUrl: Uri.parse(options.pdsUrl),
      client: _PlayerFetchClient(options.fetch),
      appViewSession: options.appViewSession,
    );
    final ref = PlayerSessionRef(
      createJSInteropWrapper(PlayerSession(session)),
    );
    _playerSessionRegistry.set(ref, session.toExternalReference);
    return ref;
  }

  DeviceAccountApiRef get deviceAccount => _api.deviceAccount;
}

Map<String, dynamic> _map(JSObject object) =>
    jsonDecode(_jsonStringify(object)) as Map<String, dynamic>;

JSObject _jsObject(Map<String, dynamic> value) {
  // JSON.parse treats arbitrary JSON keys (including "__proto__") as data.
  return _jsonParse(jsonEncode(value));
}

@JS('JSON.parse')
external JSObject _jsonParse(String text);

@JS('JSON.stringify')
external String _jsonStringify(JSAny? value);

@JS('Error')
extension type _JsError._(JSObject _) implements JSObject {
  external _JsError(String message);
}

/// Expose ordinary JavaScript Error messages to callers of the npm SDK.
JSPromise<T> _promise<T extends JSAny?>(Future<T> Function() run) => JSPromise(
  ((JSFunction resolve, JSFunction reject) {
    Future.sync(run).then<void>(
      (result) {
        resolve.callAsFunction(null, result);
      },
      onError: (Object error, StackTrace stack) {
        reject.callAsFunction(null, _jsError(error));
      },
    );
  }).toJS,
);

_JsError _jsError(Object error) {
  final result = _JsError(error.toString());
  if (error is lf.PlayerRecordException) {
    result['code'] = error.code?.toJS;
    result['statusCode'] = error.statusCode.toJS;
  }
  if (error is lf.BlobException) {
    result['code'] = error.reason.name.toJS;
    result['statusCode'] = error.statusCode?.toJS;
  }
  return result;
}
