part of 'api.dart';

PublicRecordsRef _recordsRef(lf.PublicPlayerRecords records) =>
    PublicRecordsRef(createJSInteropWrapper(PublicRecords(records)));

@JSExport()
class PlayerSession {
  PlayerSession(this._player);
  final lf.PlayerSession _player;

  String get did => _player.did;

  GameWorldsRef worlds(WorldOptions options) => GameWorldsRef(
    createJSInteropWrapper(GameWorlds(_worlds(options), () async => _player)),
  );

  JSPromise<AtBlob> uploadBlob(JSUint8Array bytes, String mimeType) =>
      _promise(() => _uploadPlayerBlob(_player, bytes, mimeType));

  JSPromise<PublicRecordsRef> publicRecords(String collection) =>
      _promise(() async => _recordsRef(_player.publicRecords(collection)));
}

Future<AtBlob> _uploadPlayerBlob(
  lf.PlayerSession player,
  JSUint8Array bytes,
  String mimeType,
) async {
  final blob = await player.uploadBlob(bytes.toDart, mimeType: mimeType);
  return AtBlob(_jsObject(blob.toJson()));
}

@JSExport()
class PublicRepository {
  PublicRepository(this._repository);
  final lf.PublicRepository _repository;

  JSPromise<JSUint8Array> readBlob(
    AtBlob blob,
    int maxBytes, [
    web.AbortSignal? signal,
  ]) => _promise(() async {
    if (signal?.aborted == true) {
      throw const lf.BlobException(lf.BlobFailure.cancelled, 'Read cancelled.');
    }
    final ref = lf.parseBlob(blob.dartify());
    final abort = Completer<void>();
    final listener = ((web.Event _) => abort.complete()).toJS;
    signal?.addEventListener('abort', listener);
    try {
      return (await _repository.readBlob(
        ref,
        maxBytes: maxBytes,
        abort: signal == null ? null : abort.future,
      )).toJS;
    } finally {
      signal?.removeEventListener('abort', listener);
    }
  });

  PublicRecordReaderRef collection(String nsid) => PublicRecordReaderRef(
    createJSInteropWrapper(PublicRecordReader(_repository.collection(nsid))),
  );
}

PlayerRecord? _record(lf.PlayerRecord? row) => row == null
    ? null
    : PlayerRecord(_jsObject({'cid': row.cid, 'value': row.value}));

@JSExport()
class PublicRecordReader {
  PublicRecordReader(this._reader);
  final lf.PublicRecordReader _reader;

  JSPromise<PlayerRecord?> load(String key) =>
      _promise(() async => _record(await _reader.load(key)));

  /// Watches the current record and later changes. Without a listener this
  /// returns a ReadableStream. With a listener it returns an unsubscribe
  /// function and sends recoverable read failures to onError.
  JSObject watch(
    String key, [
    RecordListener? onChange,
    RecordErrorListener? onError,
    int? intervalMs,
  ]) {
    final stream = _reader.watch(
      key,
      interval: Duration(milliseconds: intervalMs ?? 2000),
    );
    if (onChange == null) {
      late StreamSubscription<lf.PlayerRecord?> subscription;
      return web.ReadableStream(
        JSObject()
          ..['start'] = ((web.ReadableStreamDefaultController controller) {
            subscription = stream.listen(
              (row) {
                controller.enqueue(_record(row));
                if ((controller.desiredSize ?? 0) <= 0) subscription.pause();
              },
              onDone: () => controller.close(),
              onError: (Object error) {
                controller.error(_jsError(error));
                unawaited(subscription.cancel());
              },
            );
          }).toJS
          ..['pull'] = (() {
            if (subscription.isPaused) subscription.resume();
          }).toJS
          ..['cancel'] = (() => _promise(() async {
            await subscription.cancel();
            return null;
          })).toJS,
      );
    }
    final subscription = stream.listen(
      (row) => _notify(() => onChange.call(null, _record(row))),
      onError: (Object error) {
        if (onError != null) _notify(() => onError.call(null, _jsError(error)));
      },
    );
    return (() {
      unawaited(subscription.cancel());
    }).toJS;
  }
}

@JSExport()
class PublicRecords extends PublicRecordReader {
  PublicRecords(this._records) : super(_records);
  final lf.PublicPlayerRecords _records;

  /// Publishes the record in the player's repository and returns its new CID.
  JSPromise<JSString> save(
    String key,
    JSObject value, [
    SaveOptions? options,
  ]) => _promise(
    () async => (await _records.save(
      key,
      _map(value),
      expectedCid: options?.expectedCid,
      createOnly: options?.createOnly ?? false,
    )).toJS,
  );

  /// Atomic read-modify-write backed by AT Protocol CID compare-and-swap.
  JSPromise<PlayerRecord> update(String key, RecordUpdater updater) =>
      _promise(() async {
        final updated = await _records.update(key, (current) async {
          final raw = await _awaitJs(
            updater.call(null, current == null ? null : _jsObject(current)),
          );
          if (raw == null || !raw.isA<JSObject>()) {
            throw ArgumentError('update callback must return a JSON object');
          }
          return _map(raw as JSObject);
        });
        return _record(updated)!;
      });

  /// Deletes a record from this collection.
  JSPromise<JSAny?> delete(String key, [String? expectedCid]) =>
      _promise(() async {
        await _records.delete(key, expectedCid: expectedCid);
        return null;
      });
}

/// The game's OAuth fetch handles DPoP proofs, nonce challenges and refresh.
class _PlayerFetchClient extends http.BaseClient {
  _PlayerFetchClient(this.fetch);
  final AuthorizedFetch fetch;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final bytes = await request.finalize().toBytes();
    final signal = web.AbortController();
    if (request case http.Abortable(:final abortTrigger?)) {
      unawaited(abortTrigger.then((_) => signal.abort()));
    }
    final response = await fetch
        .call(
          null,
          request.url.toString(),
          web.RequestInit(
            method: request.method,
            headers: _jsObject(request.headers),
            body: bytes.isEmpty ? null : bytes.toJS,
            redirect: 'error',
            signal: signal.signal,
          ),
        )
        .toDart;
    final reader =
        response.body?.getReader() as web.ReadableStreamDefaultReader?;
    Stream<List<int>> body() async* {
      if (reader == null) return;
      try {
        while (true) {
          final chunk = await reader.read().toDart;
          if (chunk.done) return;
          yield (chunk.value! as JSUint8Array).toDart;
        }
      } finally {
        await reader.cancel().toDart;
        reader.releaseLock();
      }
    }

    return http.StreamedResponse(body(), response.status);
  }
}
