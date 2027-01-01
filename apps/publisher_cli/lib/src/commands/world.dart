import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:devolve_worlds/devolve_worlds.dart';

import '../failure.dart';
import 'command.dart';

/// Parses a positive duration flag such as `30m`, `24h`, `7d`, or `1d12h`.
Duration parseWorldDuration(String raw) {
  final trimmed = raw.trim().toLowerCase();
  final matches = RegExp(r'(\d+)([smhd])').allMatches(trimmed).toList();
  if (trimmed.isEmpty ||
      matches.isEmpty ||
      matches.map((m) => m.group(0)!).join() != trimmed) {
    throw FormatException(
      'Invalid duration "$raw". Use values like 30m, 24h, or 7d.',
    );
  }
  var totalSeconds = 0;
  for (final match in matches) {
    final amount = int.parse(match.group(1)!);
    final unit = match.group(2)!;
    totalSeconds += switch (unit) {
      's' => amount,
      'm' => amount * 60,
      'h' => amount * 3600,
      'd' => amount * 86400,
      _ => 0,
    };
  }
  if (totalSeconds <= 0) {
    throw FormatException('Duration "$raw" must be greater than zero.');
  }
  return Duration(seconds: totalSeconds);
}

String _resolveGameUri(String rawInput, String ownerDid) {
  final trimmed = rawInput.trim();
  if (isTid(trimmed)) {
    return 'at://$ownerDid/$catalogCollection/$trimmed';
  }
  final prefix = 'at://$ownerDid/$catalogCollection/';
  if (trimmed.startsWith(prefix) && isTid(trimmed.substring(prefix.length))) {
    return trimmed;
  }
  throw const FormatException(
    'Supply your game’s 13-character ID (or its full gg.devolve.game.catalog AT URI).',
  );
}

String _gameRkeyFromUri(String gameUri) => gameUri.split('/').last;

Uri _defaultWorldEndpoint(Uri realtime, String ownerDid, String rkey) =>
    realtime.replace(
      scheme: realtime.isScheme('https') ? 'wss' : 'ws',
      path: '/play/$ownerDid/$rkey',
      query: null,
      fragment: null,
    );

String _newInviteSecret() {
  final random = Random.secure();
  return base64Url
      .encode(List.generate(32, (_) => random.nextInt(256)))
      .replaceAll('=', '');
}

String _inviteHash(String secret) =>
    sha256.convert(utf8.encode(secret)).toString();

Object? _parseConfigFlag(String? rawConfig, Never Function(String) fail) {
  final trimmed = rawConfig?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  try {
    final jsonText = trimmed.startsWith('@')
        ? File(trimmed.substring(1)).readAsStringSync()
        : trimmed;
    return jsonDecode(jsonText);
  } on FileSystemException catch (error) {
    fail('Could not read --config file: ${error.message}');
  } on FormatException catch (error) {
    fail('Invalid --config JSON: ${error.message}');
  }
}

final class WorldCreateCommand extends CliCommand {
  WorldCreateCommand(CliRuntime runtime)
    : super(
        runtime,
        'create',
        'Create an official World under the signed-in publisher’s repository.',
      ) {
    argParser
      ..addOption(
        'game',
        valueHelp: 'GAME_ID',
        help: 'Required 13-character game ID (or catalog AT URI).',
      )
      ..addOption('label', valueHelp: 'LABEL', help: 'Optional display name.')
      ..addOption(
        'capacity',
        valueHelp: 'SLOTS',
        defaultsTo: '16',
        help:
            'Maximum simultaneous player slots (1..64 managed, 1..256 self-hosted).',
      )
      ..addFlag(
        'listed',
        defaultsTo: false,
        help: 'List this World in public discovery (discoverWorlds).',
      )
      ..addFlag(
        'require-invite',
        negatable: false,
        help: 'Require a private #invite= secret to join this World.',
      )
      ..addOption(
        'expires-in',
        valueHelp: 'DURATION',
        help: 'Optional lifetime (e.g. 24h, 7d). Omit for a permanent World.',
      )
      ..addOption(
        'hosting',
        allowed: const ['managed', 'publisher', 'player'],
        defaultsTo: 'managed',
        help: 'Hosting mode for this World.',
      )
      ..addOption(
        'endpoint',
        valueHelp: 'WS_URL',
        help: 'Optional custom ws:// or wss:// endpoint override.',
      )
      ..addOption(
        'config',
        valueHelp: 'JSON_OR_@FILE',
        help:
            'Optional JSON config object (or @path/to/config.json) stored on the World record.',
      );
  }

  @override
  Future<Json> execute() async {
    final rawGame = options.option('game');
    if (rawGame == null || rawGame.trim().isEmpty) {
      usageException('Pass --game with your game’s 13-character ID.');
    }
    final capacity = int.tryParse(options.option('capacity') ?? '');
    if (capacity == null || capacity < 1 || capacity > 256) {
      usageException('--capacity must be an integer between 1 and 256.');
    }
    final hosting = WorldHosting.values.firstWhere(
      (h) => h.wireValue == options.option('hosting'),
    );
    if (hosting == WorldHosting.managed && capacity > 64) {
      usageException('Managed Worlds support a capacity between 1 and 64.');
    }
    final rawExpires = options.option('expires-in');
    final Duration? lifetime;
    try {
      lifetime = rawExpires == null ? null : parseWorldDuration(rawExpires);
    } on FormatException catch (error) {
      usageException(error.message);
    }
    final label = options.option('label')?.trim();
    if (label != null && label.length > 120) {
      usageException('--label must be at most 120 characters.');
    }
    final listed = options.flag('listed');
    final requireInvite = options.flag('require-invite');
    final customEndpoint = options.option('endpoint')?.trim();
    final parsedConfig = _parseConfigFlag(
      options.option('config'),
      usageException,
    );

    return withPublisher((session, repo) async {
      final String gameUri;
      try {
        gameUri = _resolveGameUri(rawGame, repo.did);
      } on FormatException catch (error) {
        usageException(error.message);
      }
      final rkey = tid();
      final now = DateTime.now().toUtc();
      final secret = requireInvite ? _newInviteSecret() : null;
      final endpoint = (customEndpoint != null && customEndpoint.isNotEmpty)
          ? customEndpoint
          : _defaultWorldEndpoint(
              session.context.realtime,
              repo.did,
              rkey,
            ).toString();
      final record = WorldRecordData(
        gameUri: gameUri,
        listed: listed,
        hosting: hosting,
        capacity: capacity,
        createdAt: now,
        expiresAt: lifetime == null ? null : now.add(lifetime),
        label: label == null || label.isEmpty ? null : label,
        endpoint: endpoint,
        inviteHash: secret == null ? null : _inviteHash(secret),
        config: parsedConfig,
      );
      final saved = await repo.putRecord(
        worldCollection,
        rkey,
        record.toJson(),
        createOnly: true,
      );
      final playLink =
          gameUrl(
            session.context.gateway,
            'g',
            repo.did,
            _gameRkeyFromUri(gameUri),
          ).replace(
            queryParameters: {'world': '${repo.did}/$rkey'},
            fragment: secret == null ? null : 'invite=$secret',
          );
      return {
        'rkey': rkey,
        'uri': saved['uri'],
        'cid': saved['cid'],
        'gameUri': gameUri,
        'label': ?record.label,
        'capacity': record.capacity,
        'listed': record.listed,
        'hosting': hosting.wireValue,
        'status': record.status.wireValue,
        'endpoint': endpoint,
        'config': ?record.config,
        'playLink': playLink.toString(),
        'createdAt': record.createdAt.toIso8601String(),
        if (record.expiresAt != null)
          'expiresAt': record.expiresAt!.toIso8601String(),
      };
    });
  }
}

final class WorldUpdateCommand extends CliCommand {
  WorldUpdateCommand(CliRuntime runtime)
    : super(
        runtime,
        'update',
        'Update settings or config on an existing official World.',
        argument: 'world',
      ) {
    argParser
      ..addOption(
        'label',
        valueHelp: 'TEXT',
        help: 'New human-readable World label (max 120 characters).',
      )
      ..addFlag(
        'clear-label',
        negatable: false,
        help: 'Remove any existing label from the World.',
      )
      ..addOption(
        'capacity',
        valueHelp: 'SLOTS',
        help: 'Updated maximum simultaneous player slots.',
      )
      ..addFlag(
        'listed',
        defaultsTo: null,
        help:
            'Show (--listed) or hide (--no-listed) this World in public discovery.',
      )
      ..addFlag(
        'require-invite',
        defaultsTo: null,
        help:
            'Enable (--require-invite) or disable (--no-require-invite) invite gating.',
      )
      ..addFlag(
        'rotate-invite',
        negatable: false,
        help:
            'Mint a fresh #invite= secret and invalidate previous invite links.',
      )
      ..addOption(
        'expires-in',
        valueHelp: 'DURATION',
        help: 'Set a new deadline relative to now (e.g. 24h, 7d).',
      )
      ..addFlag(
        'clear-expiry',
        negatable: false,
        help:
            'Remove any existing expiresAt deadline to make the World permanent.',
      )
      ..addOption(
        'endpoint',
        valueHelp: 'WS_URL',
        help: 'Replace the WebSocket join endpoint URL.',
      )
      ..addOption(
        'config',
        valueHelp: 'JSON_OR_@FILE',
        help: 'Replace the World config JSON object (or @path/to/config.json).',
      )
      ..addFlag(
        'clear-config',
        negatable: false,
        help: 'Remove any existing config field from the World.',
      );
  }

  @override
  Future<Json> execute() async {
    final rkey = options.rest.single.trim();
    if (!isWorldRkey(rkey)) {
      usageException('Supply a valid World record key.');
    }
    final rawLabel = options.option('label')?.trim();
    final clearLabel = options.flag('clear-label');
    if (rawLabel != null && clearLabel) {
      usageException('Choose either --label or --clear-label, not both.');
    }
    if (rawLabel != null && rawLabel.length > 120) {
      usageException('--label must be at most 120 characters.');
    }

    final rawCap = options.option('capacity');
    int? capacity;
    if (rawCap != null) {
      capacity = int.tryParse(rawCap);
      if (capacity == null || capacity < 1 || capacity > 256) {
        usageException('--capacity must be an integer between 1 and 256.');
      }
    }

    final listed = options.wasParsed('listed') ? options.flag('listed') : null;
    final requireInvite = options.wasParsed('require-invite')
        ? options.flag('require-invite')
        : null;
    final rotateInvite = options.flag('rotate-invite');
    if (requireInvite == false && rotateInvite) {
      usageException(
        'Cannot combine --no-require-invite with --rotate-invite.',
      );
    }

    final clearExpiry = options.flag('clear-expiry');
    final rawExpires = options.option('expires-in');
    if (clearExpiry && rawExpires != null) {
      usageException('Choose either --clear-expiry or --expires-in, not both.');
    }
    final Duration? lifetime;
    try {
      lifetime = rawExpires == null ? null : parseWorldDuration(rawExpires);
    } on FormatException catch (error) {
      usageException(error.message);
    }

    final rawConfig = options.option('config');
    final clearConfig = options.flag('clear-config');
    if (rawConfig != null && clearConfig) {
      usageException('Choose either --config or --clear-config, not both.');
    }
    final parsedConfig = _parseConfigFlag(rawConfig, usageException);
    final customEndpoint = options.option('endpoint')?.trim();

    return withPublisher((session, repo) async {
      final existing = await repo.read(worldCollection, rkey);
      if (existing == null) {
        throw CliFailure('not_found', 'World $rkey was not found.');
      }
      final current = WorldRecordData.fromJson(object(existing['value']));
      final hosting = current.hosting ?? WorldHosting.managed;
      final nextCapacity = capacity ?? current.capacity;
      if (hosting == WorldHosting.managed && nextCapacity > 64) {
        usageException('Managed Worlds support a capacity between 1 and 64.');
      }
      final DateTime? nextExpiry;
      if (clearExpiry) {
        nextExpiry = null;
      } else if (lifetime != null) {
        nextExpiry = DateTime.now().toUtc().add(lifetime);
      } else {
        nextExpiry = current.expiresAt;
      }

      String? mintedSecret;
      String? nextInviteHash = current.inviteHash;
      if (requireInvite == false) {
        nextInviteHash = null;
      } else if (rotateInvite ||
          (requireInvite == true && current.inviteHash == null)) {
        mintedSecret = _newInviteSecret();
        nextInviteHash = _inviteHash(mintedSecret);
      }

      final Object? nextConfig;
      if (clearConfig) {
        nextConfig = null;
      } else if (rawConfig != null) {
        nextConfig = parsedConfig;
      } else {
        nextConfig = current.config;
      }

      final updated = WorldRecordData(
        gameUri: current.gameUri,
        listed: listed ?? current.listed,
        hosting: hosting,
        status: current.status,
        capacity: nextCapacity,
        createdAt: current.createdAt,
        expiresAt: nextExpiry,
        inviteHash: nextInviteHash,
        allowedDids: current.allowedDids,
        label: clearLabel
            ? null
            : (rawLabel != null
                  ? (rawLabel.isEmpty ? null : rawLabel)
                  : current.label),
        endpoint: (customEndpoint != null && customEndpoint.isNotEmpty)
            ? customEndpoint
            : current.endpoint,
        config: nextConfig,
      );
      final saved = await repo.putRecord(
        worldCollection,
        rkey,
        updated.toJson(),
        swapRecord: existing['cid'] as String,
      );
      final playLink =
          gameUrl(
            session.context.gateway,
            'g',
            repo.did,
            _gameRkeyFromUri(updated.gameUri),
          ).replace(
            queryParameters: {'world': '${repo.did}/$rkey'},
            fragment: mintedSecret == null ? null : 'invite=$mintedSecret',
          );
      return {
        'rkey': rkey,
        'uri': saved['uri'],
        'cid': saved['cid'],
        'gameUri': updated.gameUri,
        'label': ?updated.label,
        'capacity': updated.capacity,
        'listed': updated.listed,
        'hosting': hosting.wireValue,
        'status': updated.effectiveStatus().wireValue,
        'endpoint': ?updated.endpoint,
        'config': ?updated.config,
        if (mintedSecret != null || nextInviteHash == null)
          'playLink': playLink.toString(),
        'createdAt': updated.createdAt.toIso8601String(),
        if (updated.expiresAt != null)
          'expiresAt': updated.expiresAt!.toIso8601String(),
      };
    });
  }
}

final class WorldListCommand extends CliCommand {
  WorldListCommand(CliRuntime runtime)
    : super(
        runtime,
        'list',
        'List Worlds in the signed-in publisher’s repository.',
      ) {
    argParser
      ..addOption(
        'game',
        valueHelp: 'GAME_ID',
        help: 'Optional 13-character game ID (or catalog AT URI) to filter by.',
      )
      ..addOption(
        'cursor',
        valueHelp: 'CURSOR',
        help: 'Continue from nextCursor in a previous page.',
      );
  }

  @override
  Future<Json> execute() async {
    final rawGame = options.option('game');
    final cursor = options.option('cursor');
    if (cursor != null && (cursor.isEmpty || cursor.length > 2048)) {
      usageException('Supply the nextCursor returned by devolve world list.');
    }
    return withPublisher((session, repo) async {
      String? filterGameUri;
      if (rawGame != null && rawGame.trim().isNotEmpty) {
        try {
          filterGameUri = _resolveGameUri(rawGame, repo.did);
        } on FormatException catch (error) {
          usageException(error.message);
        }
      }
      final page = await repo.listRecords(worldCollection, cursor: cursor);
      final prefix = 'at://${repo.did}/$worldCollection/';
      final worlds = <Json>[];
      for (final row in (page['records'] as List).cast<Json>()) {
        final uri = row['uri'];
        final value = row['value'];
        if (uri is! String || !uri.startsWith(prefix) || value is! Json) {
          continue;
        }
        final rkey = uri.substring(prefix.length);
        if (!isWorldRkey(rkey)) continue;
        final WorldRecordData record;
        try {
          record = WorldRecordData.fromJson(value);
        } on FormatException {
          continue;
        }
        if (filterGameUri != null && record.gameUri != filterGameUri) {
          continue;
        }
        worlds.add({
          'rkey': rkey,
          'uri': uri,
          'cid': row['cid'],
          'gameUri': record.gameUri,
          'label': ?record.label,
          'capacity': record.capacity,
          'listed': record.listed,
          if (record.hosting != null) 'hosting': record.hosting!.wireValue,
          'status': record.effectiveStatus().wireValue,
          'endpoint': ?record.endpoint,
          'config': ?record.config,
          'createdAt': record.createdAt.toIso8601String(),
          if (record.expiresAt != null)
            'expiresAt': record.expiresAt!.toIso8601String(),
        });
      }
      return {'did': repo.did, 'worlds': worlds, 'nextCursor': ?page['cursor']};
    });
  }
}

final class WorldPauseCommand extends CliCommand {
  WorldPauseCommand(CliRuntime runtime)
    : super(
        runtime,
        'pause',
        'Temporarily suspend joins on an official World without breaking its link.',
        argument: 'world',
      );

  @override
  Future<Json> execute() async {
    final rkey = options.rest.single.trim();
    if (!isWorldRkey(rkey)) {
      usageException('Supply a valid World record key.');
    }
    return withPublisher((session, repo) async {
      final existing = await repo.read(worldCollection, rkey);
      if (existing == null) {
        throw CliFailure('not_found', 'World $rkey was not found.');
      }
      final current = WorldRecordData.fromJson(object(existing['value']));
      final updated = WorldRecordData(
        gameUri: current.gameUri,
        listed: current.listed,
        hosting: current.hosting ?? WorldHosting.managed,
        status: WorldStatus.paused,
        capacity: current.capacity,
        createdAt: current.createdAt,
        expiresAt: current.expiresAt,
        inviteHash: current.inviteHash,
        allowedDids: current.allowedDids,
        label: current.label,
        endpoint: current.endpoint,
        config: current.config,
      );
      final saved = await repo.putRecord(
        worldCollection,
        rkey,
        updated.toJson(),
        swapRecord: existing['cid'] as String,
      );
      return {
        'rkey': rkey,
        'uri': saved['uri'],
        'cid': saved['cid'],
        'status': updated.status.wireValue,
        'label': ?updated.label,
        if (updated.expiresAt != null)
          'expiresAt': updated.expiresAt!.toIso8601String(),
      };
    });
  }
}

final class WorldResumeCommand extends CliCommand {
  WorldResumeCommand(CliRuntime runtime)
    : super(
        runtime,
        'resume',
        'Resume a paused official World (and optionally clear or extend its deadline).',
        argument: 'world',
      ) {
    argParser
      ..addFlag(
        'clear-expiry',
        negatable: false,
        help:
            'Remove any existing expiresAt deadline to make the World permanent.',
      )
      ..addOption(
        'expires-in',
        valueHelp: 'DURATION',
        help: 'Set a new deadline relative to now (e.g. 24h, 7d).',
      );
  }

  @override
  Future<Json> execute() async {
    final rkey = options.rest.single.trim();
    if (!isWorldRkey(rkey)) {
      usageException('Supply a valid World record key.');
    }
    final clearExpiry = options.flag('clear-expiry');
    final rawExpires = options.option('expires-in');
    if (clearExpiry && rawExpires != null) {
      usageException('Choose either --clear-expiry or --expires-in, not both.');
    }
    final Duration? lifetime;
    try {
      lifetime = rawExpires == null ? null : parseWorldDuration(rawExpires);
    } on FormatException catch (error) {
      usageException(error.message);
    }

    return withPublisher((session, repo) async {
      final existing = await repo.read(worldCollection, rkey);
      if (existing == null) {
        throw CliFailure('not_found', 'World $rkey was not found.');
      }
      final current = WorldRecordData.fromJson(object(existing['value']));
      final DateTime? nextExpiry;
      if (clearExpiry) {
        nextExpiry = null;
      } else if (lifetime != null) {
        nextExpiry = DateTime.now().toUtc().add(lifetime);
      } else {
        nextExpiry = current.expiresAt;
      }
      final updated = WorldRecordData(
        gameUri: current.gameUri,
        listed: current.listed,
        hosting: current.hosting ?? WorldHosting.managed,
        status: WorldStatus.active,
        capacity: current.capacity,
        createdAt: current.createdAt,
        expiresAt: nextExpiry,
        inviteHash: current.inviteHash,
        allowedDids: current.allowedDids,
        label: current.label,
        endpoint: current.endpoint,
        config: current.config,
      );
      final saved = await repo.putRecord(
        worldCollection,
        rkey,
        updated.toJson(),
        swapRecord: existing['cid'] as String,
      );
      return {
        'rkey': rkey,
        'uri': saved['uri'],
        'cid': saved['cid'],
        'status': updated.effectiveStatus().wireValue,
        'label': ?updated.label,
        if (updated.expiresAt != null)
          'expiresAt': updated.expiresAt!.toIso8601String(),
      };
    });
  }
}

final class WorldDeleteCommand extends CliCommand {
  WorldDeleteCommand(CliRuntime runtime)
    : super(
        runtime,
        'delete',
        'Permanently delete an official World definition record.',
        argument: 'world',
      );

  @override
  Future<Json> execute() async {
    final rkey = options.rest.single.trim();
    if (!isWorldRkey(rkey)) {
      usageException('Supply a valid World record key.');
    }
    return withPublisher((session, repo) async {
      final existing = await repo.read(worldCollection, rkey);
      if (existing == null) {
        throw CliFailure('not_found', 'World $rkey was not found.');
      }
      await repo.deleteRecord(
        worldCollection,
        rkey,
        swapRecord: existing['cid'] as String,
      );
      return {
        'rkey': rkey,
        'uri': repo.uri(worldCollection, rkey),
        'deleted': true,
      };
    });
  }
}
