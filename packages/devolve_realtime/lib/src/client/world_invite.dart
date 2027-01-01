import 'package:devolve_worlds/devolve_worlds.dart';

import 'world_client.dart';

/// A typed world invitation pointing at `/play/<hostDid>/<rkey>` (or a local
/// `/play/<worldKey>` endpoint), plus an optional fresh-ticket callback for
/// reconnects.
final class WorldInvite {
  WorldInvite({required this.url, this.refreshToken});

  /// `wss://…/play/<hostDid>/<rkey>[?invite=…&ticket=…]`.
  final Uri url;

  /// Returns a play URL with a FRESH short-lived ticket so [WorldClient]
  /// reconnects never reuse an expired ticket.
  final Future<Uri> Function()? refreshToken;

  factory WorldInvite.fromUrl(String url) => WorldInvite(url: Uri.parse(url));

  /// Uses an advertised endpoint from a world record read from a verified repo.
  /// The caller supplies the containing repo DID in WorldId and the game's
  /// trusted publisher and catalog URI from configuration. A player-hosted
  /// world can instead use forPdsWorld with a configured realtime origin.
  factory WorldInvite.fromPublisherRecord(
    WorldRecord record, {
    required String publisherDid,
    required String gameUri,
  }) {
    if (record.id.hostDid != publisherDid ||
        record.publisherDid != publisherDid ||
        record.gameUri != gameUri ||
        record.endpoint == null) {
      throw ArgumentError(
        'World endpoint must come from the configured game publisher',
      );
    }
    final invite = WorldInvite.fromUrl(record.endpoint!);
    if (invite.worldKey.isEmpty ||
        (invite.hostDid != null && invite.worldKey != record.id.key)) {
      throw FormatException('Invalid advertised world endpoint');
    }
    return invite;
  }

  /// Valid capability routes accepted on managed realtime endpoints.
  static const validRoutes = {'play', 'relay', 'physics', 'wasm'};

  /// Builds an invitation for a PDS-backed world (`/<route>/<hostDid>/<rkey>`).
  factory WorldInvite.forPdsWorld({
    required Uri realtimeUrl,
    required String hostDid,
    required String tid,
    String route = 'play',
    String? invite,
    String? ticket,
    Future<Uri> Function()? refreshToken,
  }) => WorldInvite.forWorld(
    nodeUrl: realtimeUrl,
    worldKey: '$hostDid/$tid',
    route: route,
    invite: invite,
    ticket: ticket,
    refreshToken: refreshToken,
  );

  factory WorldInvite.forWorld({
    required Uri nodeUrl,
    required String worldKey,
    String route = 'play',
    String? ticket,
    String? invite,
    Future<Uri> Function()? refreshToken,
  }) {
    if (!const {'ws', 'wss', 'http', 'https'}.contains(nodeUrl.scheme)) {
      throw ArgumentError('Invalid realtime origin scheme');
    }
    if (!validRoutes.contains(route)) {
      throw ArgumentError.value(route, 'route', 'Unsupported world route');
    }
    final scheme = (nodeUrl.scheme == 'https' || nodeUrl.scheme == 'wss')
        ? 'wss'
        : 'ws';
    final query = <String, String>{
      if (invite != null && invite.isNotEmpty) 'invite': invite,
      if (ticket != null && ticket.isNotEmpty) 'ticket': ticket,
    };
    final base = nodeUrl.replace(
      scheme: scheme,
      path: '/$route/$worldKey',
      queryParameters: query.isEmpty ? null : query,
    );
    return WorldInvite(url: base, refreshToken: refreshToken);
  }

  static final _pdsPathPattern = RegExp(
    r'^/(play|relay|physics|wasm)/(did:[a-z]+:[A-Za-z0-9.%:_-]+)/'
    '($worldRkeyPattern)'
    r'$',
  );
  static final _simplePathPattern = RegExp(
    r'^/(play|relay|physics|wasm)/([A-Za-z0-9_-]+)$',
  );

  /// The route prefix (`play`, `relay`, `physics`, or `wasm`), or empty if custom.
  String get route =>
      _pdsPathPattern.firstMatch(url.path)?.group(1) ??
      _simplePathPattern.firstMatch(url.path)?.group(1) ??
      '';

  /// The world key from the URL path (`/<route>/<hostDid>/<rkey>` or
  /// `/<route>/<worldKey>`).
  String get worldKey {
    final pds = _pdsPathPattern.firstMatch(url.path);
    if (pds != null) return '${pds.group(2)!}/${pds.group(3)!}';
    final simple = _simplePathPattern.firstMatch(url.path);
    return simple?.group(2) ?? '';
  }

  /// The host DID when the URL targets `/<route>/<hostDid>/<rkey>`, else null.
  String? get hostDid => _pdsPathPattern.firstMatch(url.path)?.group(2);

  /// The world record key when the URL targets `/<route>/<hostDid>/<rkey>`, else null.
  String? get tid => _pdsPathPattern.firstMatch(url.path)?.group(3);

  /// The signed play ticket (`?ticket=pt_...`), when the URL carries one.
  String get ticket => url.queryParameters['ticket'] ?? '';

  /// Returns a copy of [url] with `?ticket=<ticket>` set.
  Uri withTicket(String ticket) =>
      url.replace(queryParameters: {...url.queryParameters, 'ticket': ticket});
}
