import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'package:web/web.dart' as web;

/// Optional storage interface for retaining verified game releases and replay
/// receipts outside the creator's PDS.
///
/// `apps/game_cdn` is stateless by default (serving and CID-verifying files
/// straight from AT Protocol PDS repos). Operators who want a local cache or
/// retention archive can supply any implementation of this contract (R2, S3,
/// Postgres, SQLite, etc.) via the `GAME_ARCHIVE` environment binding.
extension type ReleaseArchiveStore(JSObject _) implements JSObject {
  /// Returns metadata containing a `release` record envelope, or `null`.
  external JSObject? get(String scope, String release);

  /// Optional streaming alternative. The gateway stages and checks the full
  /// response against the manifest before exposing bytes to a reader.
  bool get hasStream => this['stream'].isA<JSFunction>();
  external JSPromise<web.Response> stream(
    String scope,
    String release,
    String cid,
  );

  /// Returns the retained bytes for [cid], or `null` if not cached.
  external JSUint8Array? bytes(String scope, String release, String cid);

  /// Returns replay receipts for [match] with `sequence > after`.
  external JSArray<JSObject> replay(
    String scope,
    String release,
    String match,
    int after,
  );
}
