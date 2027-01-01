import 'dart:convert';
import 'dart:js_interop';

import 'package:crypto/crypto.dart';
import '../lib/src/devolve_hosting.dart' show hostPromise;
import 'package:devolve_publishing/devolve_publishing.dart' as publishing;

@JS('JSON.stringify')
external String _stringify(JSAny? value);

@JS('__devolveModule')
external set _moduleExports(JSObject value);

@JSExport()
class _ReleaseRules {
  JSObject get limits =>
      {
            'maxManifest': publishing.maxManifest,
            'maxBuild': publishing.maxBuild,
            'maxFile': publishing.maxFile,
            'blueskyMaxBlobBytes': publishing.blueskyMaxBlobBytes,
          }.jsify()
          as JSObject;

  JSObject get collections =>
      {
            'collection': publishing.buildCollection,
            'catalog': publishing.catalogCollection,
          }.jsify()
          as JSObject;

  String get gatewayOrigin => publishing.defaultGateway;

  String? _text(JSAny? value) =>
      value.isA<JSString>() ? (value as JSString).toDart : null;
  bool validDid(JSAny? did) => publishing.validDid(_text(did));
  bool validRecordCid(JSAny? cid) => publishing.validRecordCid(_text(cid));
  bool validBlobCid(JSAny? cid) => publishing.validBlobCid(_text(cid));
  bool validPath(JSAny? path) => publishing.pathOK(_text(path));
  bool validOperationName(JSAny? input) {
    final name = _text(input);
    return name != null && publishing.validOperationName(name);
  }

  JSAny? workerValue(JSObject value) =>
      publishing.workerDescriptor(jsonDecode(_stringify(value))).jsify();

  JSAny? collectionValues(JSObject? worker) => publishing
      .releaseCollections(
        worker == null
            ? null
            : publishing.object(jsonDecode(_stringify(worker))),
      )
      .jsify();

  JSPromise<JSString> keyForManifest(JSObject record) =>
      hostPromise(() async => manifestKey(_stringify(record)).toJS);

  String urlForGame(String kind, String did, String key, [String? origin]) =>
      gameUrl(origin ?? gatewayOrigin, kind, did, key);

  JSPromise<JSString> fileCid(JSUint8Array bytes) =>
      hostPromise(() async => publishing.fileCid(bytes.toDart).toJS);

  JSPromise<JSString> sha256Hex(JSAny? value) => hostPromise(
    () async =>
        (value.isA<JSString>()
                ? publishing.hashSecret((value as JSString).toDart)
                : sha256.convert((value as JSUint8Array).toDart).toString())
            .toJS,
  );

  String workerDescriptor(String json) =>
      jsonEncode(publishing.workerDescriptor(jsonDecode(json)));

  String releaseCollections(String worker) => jsonEncode(
    publishing.releaseCollections(publishing.object(jsonDecode(worker))),
  );

  String manifestKey(String record) =>
      publishing.manifestKey(publishing.object(jsonDecode(record)));

  String gameUrl(String origin, String kind, String did, String key) =>
      publishing.gameUrl(Uri.parse(origin), kind, did, key).toString();

  String cidOfDigest(JSUint8Array digest) =>
      publishing.fileCidFromDigest(digest.toDart);
}

void main() {
  _moduleExports = createJSInteropWrapper(_ReleaseRules());
}
