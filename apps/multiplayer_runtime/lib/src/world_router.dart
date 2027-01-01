import 'dart:async';

import 'package:devolve_realtime/devolve_realtime.dart';
import 'package:physics_react3d/physics_react3d.dart';

import 'wasm_module_loader.dart';
import 'wasm_world_authority.dart';

/// Capability-driven world router for `apps/multiplayer_runtime`.
///
/// Matches the requested endpoint capability (`/relay/`, `/physics/`, `/wasm/`,
/// or `/play/` auto-selection) against the publisher's verified
/// `gg.devolve.game.build` manifest:
/// - `/relay/<did>/<rkey>`: native Dart [RelayWorldModule] (zero Wasmtime
///   spawn), always available for Realtime-enabled games.
/// - `/physics/<did>/<rkey>`: native 20 Hz `ReactPhysics3D` [PhysicsWorldModule]
///   loading verified `.dphys` scenes in memory via `loadScene` and live SDK
///   scene commands.
/// - `/wasm/<did>/<rkey>`: sandboxed [WasmWorldAuthority] with module CID,
///   tick rate, capacity cap, and caller policy taken strictly from the
///   publisher's verified release.
///
/// A single game release can combine all three capabilities and even use them
/// concurrently on the same World.
class WorldModuleRouter {
  WorldModuleRouter({
    required this.wasmFactory,
    required this.resolveRelease,
    this.loadPhysicsScene,
    this.physicsBackendFactory,
    this.forceWasm = false,
    this.allowInlineModules = false,
    this.resumeGrace = const Duration(seconds: 15),
    this.maxInboundMessagesPerSecond = WorldInstance.defaultMaxPacketsPerSecond,
    this.physicsMaxInboundMessagesPerSecond,
    this.maxInboundBytesPerSecond = 0,
    this.maxOutboundFanoutBytesPerSecond = 0,
  });

  final WasmAuthorityFactory wasmFactory;
  final Future<ResolvedGameRelease> Function(String gameUri) resolveRelease;
  final Future<PhysicsScene> Function({
    required ResolvedGameRelease release,
    required PhysicsSceneSource source,
  })?
  loadPhysicsScene;
  final PhysicsBackend Function()? physicsBackendFactory;
  final bool forceWasm;
  final bool allowInlineModules;
  final Duration resumeGrace;
  final int maxInboundMessagesPerSecond;
  final int? physicsMaxInboundMessagesPerSecond;
  final int maxInboundBytesPerSecond;
  final int maxOutboundFanoutBytesPerSecond;

  Future<String> autoService(String game, Map<String, dynamic> config) async {
    final release = await resolveRelease(game);
    return _select(release, config);
  }

  String _select(ResolvedGameRelease release, Map<String, dynamic> config) {
    if (release.hasRoomWorker &&
        (!release.hasPhysics || config['blob'] is String))
      return 'wasm';
    if (release.hasPhysics && !release.hasRoomWorker) return 'physics';
    return 'relay';
  }

  Future<BuiltWorld> build(
    String worldKey,
    Map<String, dynamic> config, {
    WorldCaller? caller,
  }) async {
    final requestedService = (config['service'] as String?) ?? 'auto';
    final wantsWasm = requestedService == 'wasm' || requestedService == 'auto';
    final inline = config['module'];
    // Native tests and opt-in development inline modules have no release.
    if (forceWasm ||
        (allowInlineModules &&
            wantsWasm &&
            inline is String &&
            inline.isNotEmpty)) {
      return wasmFactory.build(worldKey, config, caller: caller);
    }

    final gameUri = config['game'];
    if (gameUri is! String || gameUri.isEmpty) {
      throw const WorldException(
        'invalid_config',
        'World requires a game catalog AT URI.',
      );
    }

    final rawCapacity = config['capacity'];
    final requestedCapacity = rawCapacity is int ? rawCapacity : 16;
    if (requestedCapacity < 1 || requestedCapacity > 64) {
      throw const WorldException(
        'invalid_config',
        'World capacity must be between 1 and 64.',
      );
    }

    final release = await resolveRelease(gameUri);

    final String targetService;
    switch (requestedService) {
      case 'relay':
      case 'physics':
      case 'wasm':
        targetService = requestedService;
      case 'auto':
        targetService = _select(release, config);
      default:
        throw WorldException(
          'invalid_config',
          'Unsupported world service "$requestedService".',
        );
    }

    switch (targetService) {
      case 'relay':
        final module = RelayWorldModule(capacity: requestedCapacity);
        return (
          instance: WorldInstance(
            module,
            simulationHz: 10,
            resumeGrace: resumeGrace,
            worldKey: worldKey,
            maxInboundMessagesPerSecond: maxInboundMessagesPerSecond,
            maxInboundBytesPerSecond: maxInboundBytesPerSecond,
            maxOutboundFanoutBytesPerSecond: maxOutboundFanoutBytesPerSecond,
          ),
          destroyOnIdle: true,
          onDispose: null,
        );
      case 'physics':
        final physics = release.physics;
        if (physics == null) {
          throw const WorldException(
            'capability_not_enabled',
            'Game release does not declare the physics service.',
          );
        }
        final loader = loadPhysicsScene;
        Future<PhysicsScene> loadScene(PhysicsSceneSource source) async {
          final latestRelease = await resolveRelease(gameUri);
          return loader!(release: latestRelease, source: source);
        }

        final module = PhysicsWorldModule.managed(
          capacity: requestedCapacity,
          backend: (physicsBackendFactory ?? React3dPhysicsBackend.new)(),
          callers: physics.callers,
          scope: release.scope,
          onLoadScene: loader == null ? null : loadScene,
        );
        if (!module.admits(caller?.identity, caller?.guest)) {
          module.dispose();
          throw const WorldException(
            'caller_denied',
            'Caller denied by release.',
          );
        }
        return (
          instance: WorldInstance(
            module,
            simulationHz: PhysicsWorldModule.defaultHz,
            resumeGrace: resumeGrace,
            worldKey: worldKey,
            maxInboundMessagesPerSecond:
                physicsMaxInboundMessagesPerSecond ??
                maxInboundMessagesPerSecond,
            maxInboundBytesPerSecond: maxInboundBytesPerSecond,
            maxOutboundFanoutBytesPerSecond: maxOutboundFanoutBytesPerSecond,
          ),
          destroyOnIdle: true,
          onDispose: null,
        );
      case 'wasm':
        final roomWorker = release.roomWorker;
        if (roomWorker == null) {
          throw const WorldException(
            'capability_not_enabled',
            'Game release does not declare the stateful-worker service.',
          );
        }
        final blob = config['blob'] ?? roomWorker.moduleCid;
        if (blob is! String || !roomWorker.includesModule(blob)) {
          throw const WorldException(
            'invalid_config',
            'World blob must select a published room worker module.',
          );
        }
        final verifiedConfig = <String, dynamic>{
          for (final entry in config.entries)
            if (!{'module', 'publisher', 'sha256'}.contains(entry.key))
              entry.key: entry.value,
          'blob': blob,
          'tickHz': roomWorker.tickHz,
          'capacity': requestedCapacity.clamp(1, roomWorker.maxCapacity),
        };
        return wasmFactory.build(
          worldKey,
          verifiedConfig,
          caller: caller,
          roomWorker: roomWorker,
        );
      default:
        throw const WorldException(
          'invalid_config',
          'Unsupported world service.',
        );
    }
  }
}
