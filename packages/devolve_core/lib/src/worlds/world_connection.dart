part of '../facade/devolve_facade.dart';

/// Games can supply a binary codec for custom message types. By default
/// [WorldConnection] uses UTF-8 JSON values.
final class WorldMessageCodec<T> {
  const WorldMessageCodec({required this.encode, required this.decode});
  final Uint8List Function(T) encode;
  final T Function(Uint8List) decode;
}

/// An authenticated live message received over the stateless stock relay.
final class WorldMessage<T> {
  const WorldMessage(this.senderDid, this.message, {this.isDirect = false});
  final String senderDid;
  final T message;

  /// `true` when delivered strictly to this user via [WorldConnection.sendTo].
  final bool isDirect;
}

/// A live connection to a World using Devolve's stateless stock relay.
final class WorldConnection<T> {
  WorldConnection._(this.world, this.user, this._client, this._codec) {
    _client.messages.listen(_receive);
    _client.onEvent = (event) {
      switch (event['kind']) {
        case 'reconnecting':
          _verified = false;
        case 'reconnected':
          _identify();
        case 'closed':
          unawaited(leave());
      }
    };
    _identify();
  }

  final World world;
  final AuthenticatedUser user;
  final WorldClient _client;
  final WorldMessageCodec<T>? _codec;
  final _ready = Completer<void>();
  final _messages = StreamController<WorldMessage<T>>.broadcast();
  final _joins = StreamController<String>.broadcast();
  final _leaves = StreamController<String>.broadcast();
  List<String> _participants = const [];
  Timer? _timeout;
  bool _verified = false;
  Future<void>? _closing;

  bool get connected => _verified && _client.connected;
  bool get closed => _closing != null;

  /// Verified DIDs of all currently connected participants, ordered strictly by
  /// join time (`participants.first` is the longest-connected participant).
  List<String> get participants => _participants;

  Stream<WorldMessage<T>> get onMessage => _messages.stream;
  Stream<String> get onJoin => _joins.stream;
  Stream<String> get onLeave => _leaves.stream;

  // Legacy packets start with a slot (1..64) or '{'. An empty 0xff
  // request opts in to authenticated messages and asks for our own DID.
  static const _broadcastMarker = 0xff;
  static const _directMarker = 0xfe;
  static const _maxPayload = 1023;
  static const _maxDidBytes = 512;

  void _identify() {
    _timeout?.cancel();
    _timeout = Timer(_client.joinTimeout, () {
      _fail('The relay did not confirm the signed-in user');
    });
    _client.sendBytes(Uint8List.fromList([_broadcastMarker]));
  }

  void _fail(String reason) {
    if (!_ready.isCompleted) _ready.completeError(StateError(reason));
    unawaited(leave());
  }

  void _receive(Uint8List frame) {
    if (closed || frame.isEmpty || !_client.connected) return;
    final marker = frame.first;
    if (marker == 0x7b) {
      _roster(frame);
      return;
    }
    if ((marker != _broadcastMarker && marker != _directMarker) ||
        frame.length < 4) {
      return;
    }
    final end = 3 + (frame[1] << 8) + frame[2];
    if (end <= 3 || end > frame.length || frame.length - end > _maxPayload) {
      return;
    }
    final String did;
    try {
      did = utf8.decode(Uint8List.sublistView(frame, 3, end));
    } on FormatException {
      return;
    }
    if (!did.startsWith('did:')) return;
    if (end == frame.length) {
      if (marker != _broadcastMarker) return;
      if (did != user.did) {
        _fail('The play ticket belongs to another user');
        return;
      }
      _timeout?.cancel();
      _verified = true;
      if (!_ready.isCompleted) _ready.complete();
      return;
    }
    if (!_verified) return;
    final bytes = Uint8List.sublistView(frame, end);
    final codec = _codec;
    try {
      final message = codec == null
          ? jsonDecode(utf8.decode(bytes)) as T
          : codec.decode(bytes);
      _messages.add(
        WorldMessage(did, message, isDirect: marker == _directMarker),
      );
    } catch (_) {
      // Discard an invalid peer payload without interrupting the stream.
    }
  }

  void _roster(Uint8List frame) {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(frame));
    } on FormatException {
      return;
    }
    List<String>? next;
    if (decoded case {'participants': final List<dynamic> raw}) {
      final seen = <String>{};
      next = <String>[];
      for (final item in raw) {
        if (item is! String) return;
        if (item.startsWith('did:') && seen.add(item)) {
          next.add(item);
        }
      }
    } else if (decoded case {'players': final Map<String, dynamic> players}) {
      next = <String>[
        for (final did in players.keys)
          if (did.startsWith('did:')) did,
      ];
    }
    if (next == null) return;

    final previous = _participants.toSet();
    final currentSet = next.toSet();
    _participants = List.unmodifiable(next);
    for (final peerDid in previous) {
      if (!currentSet.contains(peerDid)) _leaves.add(peerDid);
    }
    for (final peerDid in next) {
      if (!previous.contains(peerDid)) _joins.add(peerDid);
    }
  }

  Uint8List _encodePayload(T message) {
    final bytes = _codec?.encode(message) ?? utf8.encode(jsonEncode(message));
    if (bytes.isEmpty || bytes.length > _maxPayload) {
      throw RangeError.range(bytes.length, 1, _maxPayload, 'message length');
    }
    return Uint8List.fromList(bytes);
  }

  /// Broadcasts [message] to all other connected participants.
  Future<void> broadcast(T message) async {
    final bytes = _encodePayload(message);
    _send(
      Uint8List(bytes.length + 1)
        ..[0] = _broadcastMarker
        ..setAll(1, bytes),
    );
  }

  /// Sends [message] strictly to [targetDid] without broadcasting to other
  /// participants in the World.
  Future<void> sendTo(String targetDid, T message) async {
    if (!targetDid.startsWith('did:')) {
      throw ArgumentError.value(targetDid, 'targetDid', 'Expected a valid DID');
    }
    final targetBytes = utf8.encode(targetDid);
    if (targetBytes.isEmpty || targetBytes.length > _maxDidBytes) {
      throw RangeError.range(targetBytes.length, 1, _maxDidBytes, 'targetDid');
    }
    final bytes = _encodePayload(message);
    _send(
      Uint8List(3 + targetBytes.length + bytes.length)
        ..[0] = _directMarker
        ..[1] = (targetBytes.length >> 8) & 0xff
        ..[2] = targetBytes.length & 0xff
        ..setRange(3, 3 + targetBytes.length, targetBytes)
        ..setRange(
          3 + targetBytes.length,
          3 + targetBytes.length + bytes.length,
          bytes,
        ),
    );
  }

  void _send(Uint8List bytes) {
    if (!connected) throw StateError('World connection is unavailable');
    _client.sendBytes(bytes);
  }

  Future<void> leave() => _closing ??= _close();

  Future<void> _close() async {
    _timeout?.cancel();
    _verified = false;
    _client.onEvent = null;
    if (!_ready.isCompleted) {
      _ready.completeError(StateError('World closed during join'));
    }
    _participants = const [];
    unawaited(_messages.close());
    unawaited(_joins.close());
    unawaited(_leaves.close());
    await _client.close();
  }
}
