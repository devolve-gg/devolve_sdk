part of 'api.dart';

@JSExport()
class DeviceAccountApi {
  JSPromise<DeviceAccountRef> create(DeviceAccountOptions options) =>
      _promise(() => _create(options));

  Future<DeviceAccountRef> _create(DeviceAccountOptions options) async {
    final keystore =
        options.keystore ??
        _Module().openKeystore(
          KeystoreOptions(_jsObject({'passphrase': ?options.passphrase})),
        );
    final store = _GuestKeystore(keystore);
    final identity = lf.DevolveIdentity(
      nodeUrl: Uri.parse(options.host),
      store: store,
    );
    final cached = await store.load();
    final expiry = cached?.sessionExpiresAt;
    final lf.GuestPlayerSession session;
    if (cached != null &&
        cached.session != null &&
        expiry != null &&
        expiry.isAfter(DateTime.now())) {
      session = lf.GuestPlayerSession(
        did: cached.did,
        handle: cached.handle,
        session: cached.session!,
        sessionExpiresAt: expiry,
      );
    } else {
      session = await identity.ensureGuest(
        challengeToken: options.challengeToken,
      );
    }
    return _device(identity, session, keystore);
  }

  JSPromise<DeviceAccountRef> recover(RecoverAccountOptions options) =>
      _promise(() => _recover(options));

  Future<DeviceAccountRef> _recover(RecoverAccountOptions options) async {
    final keystore = options.keystore;
    final identity = lf.DevolveIdentity(
      nodeUrl: Uri.parse(options.host),
      store: _GuestKeystore(keystore),
    );
    final session = await _recoverIdentity(identity);
    return _device(identity, session, keystore);
  }

  DeviceAccountRef _device(
    lf.DevolveIdentity identity,
    lf.GuestPlayerSession session,
    KeystoreRef keystore,
  ) => DeviceAccountRef(
    createJSInteropWrapper(DeviceAccount(identity, session, keystore)),
  );
}

@JSExport()
class DeviceAccount {
  DeviceAccount(this._identity, this._session, this._keystore);

  final lf.DevolveIdentity _identity;
  lf.GuestPlayerSession _session;
  final KeystoreRef _keystore;

  String get did => _session.did;
  String get handle => _session.handle;
  String get session => _session.session;
  String get sessionExpiresAt => _session.sessionExpiresAt.toIso8601String();
  KeystoreRef get keystore => _keystore;

  Future<lf.GuestPlayerSession>? _recovering;

  /// Managed worlds use a fresh device play ticket on every connection.
  GameWorldsRef worlds(WorldOptions options) {
    final client = _worlds(
      options,
      deviceTicket: (id) => _identity.playTicket(
        bearerSession: _session.session,
        hostDid: id.hostDid,
        tid: id.rkey,
      ),
    );
    return GameWorldsRef(
      createJSInteropWrapper(GameWorlds(client, _pdsPlayer)),
    );
  }

  /// Opens a public collection, recovering PDS credentials for a cached login.
  JSPromise<PublicRecordsRef> publicRecords(String collection) =>
      _promise(() async {
        return _recordsRef((await _pdsPlayer()).publicRecords(collection));
      });

  JSPromise<AtBlob> uploadBlob(JSUint8Array bytes, String mimeType) => _promise(
    () async => _uploadPlayerBlob(await _pdsPlayer(), bytes, mimeType),
  );

  Future<lf.GuestPlayerSession> _pdsPlayer() async {
    var player = _session;
    if (!player.canWritePds) {
      _recovering ??= _recoverIdentity(_identity).whenComplete(() {
        _recovering = null;
      });
      player = await _recovering!;
      if (player.did != did) {
        throw StateError('The guest account has changed.');
      }
      _session = player;
    }
    return player;
  }

  JSPromise<SessionRef> joinSession(DeviceSessionOptions options) =>
      _promise(() => _joinSession(options));

  Future<SessionRef> _joinSession(DeviceSessionOptions options) async {
    final policy = _policy(options, defaultOrigin: _identity.nodeUrl);
    final target = _target(options, policy);
    final invite = lf.WorldInvite(url: target);
    Future<Uri> refresh() async {
      policy.requireTrusted(target);
      final ticket = await _identity.playTicket(
        bearerSession: _session.session,
        hostDid: invite.hostDid,
        tid: invite.tid,
      );
      return invite.withTicket(ticket);
    }

    final url = await refresh();
    return _join(options, invitedUrl: url, refresh: refresh, policy: policy);
  }
}

class _GuestKeystore implements lf.GuestAccountStore {
  _GuestKeystore(this._keystore);
  final KeystoreRef _keystore;
  String? _createdAt;

  @override
  Future<lf.GuestDeviceAccount?> load() async {
    final entry = await _keystore.load().toDart;
    if (entry == null) return null;
    _createdAt = entry.createdAt;
    return lf.GuestDeviceAccount(
      did: entry.did,
      handle: entry.handle,
      recoveryKey: _map(entry.privateJwk),
      session: entry.session?.token,
      sessionExpiresAt: DateTime.tryParse(entry.session?.expiresAt ?? ''),
    );
  }

  @override
  Future<void> save(lf.GuestDeviceAccount account) async {
    final key = account.recoveryKey;
    await _keystore
        .save(
          KeystoreEntry(
            _jsObject({
              'did': account.did,
              'handle': account.handle,
              'privateJwk': key,
              'publicJwk': {
                for (final field in ['kty', 'crv', 'x', 'y']) field: key[field],
              },
              'createdAt': _createdAt ??= DateTime.now()
                  .toUtc()
                  .toIso8601String(),
              if (account.session != null && account.sessionExpiresAt != null)
                'session': {
                  'token': account.session,
                  'expiresAt': account.sessionExpiresAt!.toIso8601String(),
                },
            }),
          ),
        )
        .toDart;
  }

  @override
  Future<void> clear() async {
    await _keystore.clear().toDart;
  }
}

Future<lf.GuestPlayerSession> _recoverIdentity(
  lf.DevolveIdentity identity,
) async {
  try {
    return await identity.recover();
  } on lf.GuestIdentityException catch (error) {
    if (error.statusCode case final status?) {
      throw StateError('recovery failed ($status): ${error.message}');
    }
    rethrow;
  }
}
