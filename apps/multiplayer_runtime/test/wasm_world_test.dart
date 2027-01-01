import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:devolve_core/devolve_core.dart';
import 'package:devolve_publishing/devolve_publishing.dart'
    show fileCid, hashJson;
import 'package:devolve_publishing/wasm_abi.dart'
    show readWasmEventHeader, wasmEventHeaderSize, wasmEventStride;
import 'package:devolve_realtime/devolve_realtime.dart';
import 'package:devolve_multiplayer_runtime/multiplayer_runtime.dart';
import 'package:test/test.dart';

String _hostBinary() {
  final debug = File('wasm_host/target/debug/devolve-wasm-host');
  if (debug.existsSync()) return debug.absolute.path;
  final release = File('wasm_host/target/release/devolve-wasm-host');
  if (release.existsSync()) return release.absolute.path;
  throw StateError('devolve-wasm-host binary not built');
}

void main() {
  late WasmHost host;
  late List<int> counterWasm;

  setUpAll(() {
    counterWasm = File('test/fixtures/counter.wasm').readAsBytesSync();
    host = WasmHost(_hostBinary());
  });

  tearDownAll(() async {
    await host.close();
  });

  Future<({HttpServer server, RealtimeServer realtime, Uri base})>
  startRealtime({
    required int tickHz,
    WasmWorldPersistence? persistence,
    WasmModuleLoader? loadModule,
  }) async {
    const hostDid = 'did:plc:wasmhost';
    const tid = '3k2a222222222';
    final wasmFactory = WasmAuthorityFactory(
      host: host,
      loadModule: loadModule ?? (_) async => counterWasm,
      persistence: persistence,
    );
    final realtime = RealtimeServer(
      requirePlayTicket: false,
      worldBuilder: wasmFactory.build,
      fetchWorldRecord: (did, rkey) async =>
          did == hostDid && (rkey == tid || rkey == '3k2a333333333')
          ? {
              'game': 'at://$hostDid/gg.devolve.game.catalog/$tid',
              'capacity': 4,
              'expiresAt': DateTime.now()
                  .toUtc()
                  .add(const Duration(hours: 1))
                  .toIso8601String(),
              'config': {'capacity': 4, 'tickHz': tickHz},
            }
          : null,
    );
    wasmFactory.onFatalError = (key) =>
        unawaited(realtime.supervisor.destroy(key));

    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) async {
      if (!await realtime.handle(request)) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      }
    });
    return (
      server: server,
      realtime: realtime,
      base: Uri.parse('http://127.0.0.1:${server.port}'),
    );
  }

  test(
    'world startup retries an unavailable authority and shares setup across worlds',
    () async {
      final appview = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => appview.close(force: true));
      final ensureStarted = Completer<void>();
      final allowCreation = Completer<void>();
      var attempts = 0;
      appview.listen((req) async {
        if (req.uri.path == '/internal/worker/authority') {
          final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
          expect(body['ensure'], true);
          expect(body.containsKey('provision'), isFalse);
          attempts++;
          if (attempts == 1) {
            req.response.statusCode = 502;
            req.response.write('{"error":"pds_account_creation_failed"}');
          } else {
            if (!ensureStarted.isCompleted) ensureStarted.complete();
            await allowCreation.future;
            req.response.write(
              jsonEncode({
                'did': 'did:plc:authority222222222222222',
                'pdsUrl': 'http://127.0.0.1:${appview.port}',
              }),
            );
          }
        } else {
          // Worlds restore private state through the AppView checkpoint API.
          expect(req.uri.path, '/internal/worker/checkpoint');
          req.response.write('{"checkpoint":null}');
        }
        await req.response.close();
      });

      final authorities = Authorities(
        nodeOrigin: 'http://127.0.0.1:${appview.port}',
        internalToken: 'worker-secret',
        allowPrivateNetwork: true,
      );
      addTearDown(authorities.close);
      final bothModulesLoaded = Completer<void>();
      var loads = 0;
      final runtime = await startRealtime(
        tickHz: 0,
        persistence: AuthorityWorldPersistence(authorities),
        loadModule: (_) async {
          if (++loads == 3) bothModulesLoaded.complete();
          return counterWasm;
        },
      );
      addTearDown(() async {
        await runtime.server.close(force: true);
        await runtime.realtime.close();
      });
      final first = runtime.base.resolve(
        '/play/did:plc:wasmhost/3k2a222222222',
      );
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.getUrl(first);
      req.headers.set('Connection', 'Upgrade');
      req.headers.set('Upgrade', 'websocket');
      req.headers.set('Sec-WebSocket-Version', '13');
      req.headers.set('Sec-WebSocket-Key', 'dGhlIHNhbXBsZSBub25jZQ==');
      final res = await req.close();
      final body = jsonDecode(await utf8.decoder.bind(res).join()) as Map;
      expect(res.statusCode, 503);
      expect(body['error']['code'], 'authority_unavailable');
      expect(runtime.realtime.supervisor.worlds, isEmpty);

      final joins = Future.wait([
        WebSocket.connect(first.replace(scheme: 'ws').toString()),
        WebSocket.connect(
          first.resolve('3k2a333333333').replace(scheme: 'ws').toString(),
        ),
      ]);
      await bothModulesLoaded.future;
      await ensureStarted.future;
      expect(runtime.realtime.supervisor.worlds, isEmpty);
      allowCreation.complete();
      for (final socket in await joins) {
        await socket.close();
      }
      expect(attempts, 2);
    },
  );

  test('inline modules skip authority setup, even with a game URI', () async {
    final authorities = Authorities();
    addTearDown(authorities.close);
    final factory = WasmAuthorityFactory(
      host: host,
      loadModule: (_) async => counterWasm,
      persistence: AuthorityWorldPersistence(authorities),
    );
    final built = await factory.build('inline-world', {
      'game': 'at://did:plc:wasmhost/gg.devolve.game.catalog/3k2a222222222',
      'module': base64Encode(counterWasm),
    });
    await built.instance.close();
    await built.onDispose!();
  });

  Future<
    ({
      WasmWorldAuthority authority,
      _RecordingSink sink,
      _MemoryPersistence persistence,
    })
  >
  timedWorld({
    required int tickHz,
    required int Function() nowEpochMs,
    required int Function() nowMonotonicUs,
  }) async {
    final host = WasmHost(_hostBinary());
    addTearDown(host.close);
    final persistence = _MemoryPersistence();
    final factory = WasmAuthorityFactory(
      host: host,
      loadModule: (_) async =>
          File('test/fixtures/timing.wasm').readAsBytesSync(),
      persistence: persistence,
      nowEpochMs: nowEpochMs,
      nowMonotonicUs: nowMonotonicUs,
    );
    final built = await factory.build('timed-world', {
      'game': 'at://did:plc:test/gg.devolve.game.catalog/timing',
      'capacity': 2,
      'tickHz': tickHz,
    });
    final authority = built.instance.module as WasmWorldAuthority;
    addTearDown(authority.closeHostInstance);
    final sink = _RecordingSink();
    authority.attachSink(sink);
    return (authority: authority, sink: sink, persistence: persistence);
  }

  test(
    'the Wasm batch preserves cross-player arrival order and event ages',
    () async {
      const epoch = 1796814000123;
      var us = 0;
      final (:authority, :sink, persistence: _) = await timedWorld(
        tickHz: 60,
        nowEpochMs: () => epoch,
        nowMonotonicUs: () => us,
      );
      authority.onJoin(1, 'did:plc:first');
      authority.onJoin(2, 'did:plc:second');
      us = 200;
      authority.onInput(1, Uint8List.fromList([0]));
      us = 1000;
      authority.onInput(1, Uint8List.fromList([1]));
      us = 4000;
      authority.onInput(2, Uint8List.fromList([2]));
      us = 6000;
      authority.onReconnect(2);
      us = 9000;
      authority.onInput(1, Uint8List.fromList([3]));
      us = 16000;
      authority.update(1 / 60);
      await _waitFor(() => sink.binaries.isNotEmpty);

      final payload = sink.binaries.single;
      final view = ByteData.sublistView(payload);
      expect(view.getUint64(0, Endian.little), epoch);
      final arrived = <List<Object>>[];
      var offset = 8;
      while (offset < payload.length) {
        final header = readWasmEventHeader(view, offset);
        final start = offset + wasmEventHeaderSize;
        expect(start % 8, 0);
        arrived.add([
          header.tag,
          header.slot,
          header.ageUs,
          payload.sublist(start, start + header.length),
        ]);
        offset += wasmEventStride(header.length);
      }
      expect(offset, payload.length);
      expect(arrived, [
        [wasmTagJoin, 1, 16000, utf8.encode('did:plc:first')],
        [wasmTagJoin, 2, 16000, utf8.encode('did:plc:second')],
        [
          wasmTagInput,
          1,
          15000,
          [1],
        ],
        [
          wasmTagInput,
          2,
          12000,
          [2],
        ],
        [wasmTagReconnect, 2, 10000, <int>[]],
        [
          wasmTagInput,
          1,
          7000,
          [3],
        ],
      ]);
    },
  );

  test(
    'a later small event waits behind an event deferred by the batch cap',
    () async {
      final (:authority, :sink, persistence: _) = await timedWorld(
        tickHz: 0,
        nowEpochMs: () => 1796814000123,
        nowMonotonicUs: () => 1000,
      );
      const did = 'did:plc:first';
      authority.onJoin(1, did);
      authority.onJoin(2, did);
      final largeInput = Uint8List(8 * 1024);
      final smallInput = Uint8List.fromList([42]);
      authority.onInput(1, largeInput);
      authority.onInput(2, largeInput);
      authority.onInput(1, smallInput);
      await _waitFor(() => sink.binaries.length == 2);

      const clockBytes = 8;
      final largeStride = wasmEventStride(largeInput.length);
      final firstInput = clockBytes + 2 * wasmEventStride(did.length);
      final first = ByteData.sublistView(sink.binaries.first);
      expect(readWasmEventHeader(first, firstInput).slot, 1);
      expect(first.lengthInBytes, firstInput + largeStride);

      final second = ByteData.sublistView(sink.binaries.last);
      expect(readWasmEventHeader(second, clockBytes).slot, 2);
      final lastInput = clockBytes + largeStride;
      expect(readWasmEventHeader(second, lastInput).slot, 1);
      expect(second.getUint8(lastInput + wasmEventHeaderSize), 42);
    },
  );

  for (final tickHz in [0, 60]) {
    test(
      'step and close timestamps stay monotonic at tickHz=$tickHz',
      () async {
        const epoch = 1796814000123;
        var nowMs = epoch;
        var us = 0;
        final (:authority, :sink, :persistence) = await timedWorld(
          tickHz: tickHz,
          nowEpochMs: () => nowMs,
          nowMonotonicUs: () => us,
        );
        authority.onJoin(1, 'did:plc:first');
        authority.update(1 / 60);
        await _waitFor(() => sink.binaries.length == 1);

        nowMs = epoch - 20;
        us += 16000;
        authority.onInput(1, Uint8List.fromList([1]));
        authority.update(1 / 60);
        await _waitFor(() => sink.binaries.length == 2);

        nowMs = epoch + 10;
        us += 16000;
        authority.onInput(1, Uint8List.fromList([2]));
        authority.update(1 / 60);
        await _waitFor(() => sink.binaries.length == 3);
        expect(
          sink.binaries.map(
            (bytes) => ByteData.sublistView(bytes).getUint64(0, Endian.little),
          ),
          [epoch, epoch, epoch + 10],
        );

        nowMs = epoch - 10;
        await authority.closeHostInstance();
        expect(persistence.checkpoints, hasLength(1));
        expect(
          ByteData.sublistView(
            persistence.checkpoints.single,
          ).getUint64(0, Endian.little),
          epoch + 10,
        );
      },
    );
  }

  test(
    'HTTP worlds enforce signed caller roles on cold and live joins and send only a grant ID',
    () async {
      const publisher = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
      const player = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
      const tid = '3k2a222222222';
      const scope = 'g/$publisher/$tid';
      final wasm = File('test/fixtures/http.wasm').readAsBytesSync();
      final grant = {
        'method': 'GET',
        'module': 'http.wasm',
        'url': 'https://api.example.org/',
        'moduleCid': fileCid(wasm),
        'world': {
          'callers': ['player'],
          'tickHz': 0,
          'capacity': 2,
        },
        'auth': {'header': 'authorization', 'secret': 'private'},
      };
      final broker = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => broker.close(force: true));
      var calls = 0;
      broker.listen((request) async {
        calls++;
        expect(request.uri.path, '/internal/worker/http');
        expect(request.headers.value('authorization'), 'Bearer internal');
        expect(jsonDecode(await utf8.decoder.bind(request).join()), {
          'scope': scope,
          'grant': hashJson(grant),
          'body': null,
        });
        if (calls == 2) {
          request.response.statusCode = 403;
          request.response.write('{"error":"http_paused"}');
        } else {
          request.response.write('{"status":200,"body":"b2s="}');
        }
        await request.response.close();
      });
      final authorities = Authorities(
        nodeOrigin: 'http://127.0.0.1:${broker.port}',
        allowPrivateNetwork: true,
        internalToken: 'internal',
      );
      addTearDown(authorities.close);
      final pool = Platform.isLinux
          ? WasmHostPool(_hostBinary(), maxHttpWorlds: 1)
          : null;
      if (pool != null) addTearDown(pool.close);
      final factory = WasmAuthorityFactory(
        host: pool == null ? host : null,
        pool: pool,
        loadModule: (_) async => fail('unexpected unverified load'),
        loadVerified: (_) async =>
            (bytes: wasm, scope: scope, rules: [grant], roomWorker: null),
        requestHttp: authorities.workerHttp,
      );
      final signer = PlayTicketSigner('t' * 32);
      final realtime = RealtimeServer(
        playTicketSigner: signer,
        requirePlayTicket: false,
        worldBuilder: factory.build,
        fetchWorldRecord: (_, _) async => {
          'game': 'at://$publisher/gg.devolve.game.catalog/$tid',
          'expiresAt': DateTime.now()
              .toUtc()
              .add(const Duration(hours: 1))
              .toIso8601String(),
          'config': {
            'blob': fileCid(wasm),
            'tickHz': 60,
            'capacity': 64,
            'callers': ['guest'],
            'caller': {'identity': player, 'guest': false},
          },
        },
      );
      final server = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() async {
        await server.close(force: true);
        await realtime.close();
      });
      server.listen((req) async => realtime.handle(req));
      Future<WebSocket> join({bool? guest, bool anonymous = false}) {
        final ticket = signer.issue(
          did: player,
          hostDid: player,
          tid: tid,
          guest: guest,
        );
        final url = 'ws://127.0.0.1:${server.port}/play/$player/$tid';
        return WebSocket.connect(anonymous ? url : '$url?ticket=$ticket');
      }

      final rejected = throwsA(isA<WebSocketException>());
      await expectLater(join(guest: true), rejected);
      await expectLater(join(anonymous: true), rejected);
      await expectLater(join(), rejected);
      expect(realtime.supervisor.world('$player/$tid'), isNull);
      expect(calls, 0);
      final socket = await join(guest: false);
      addTearDown(socket.close);
      final messages = StreamIterator(socket);
      addTearDown(messages.cancel);
      Future<dynamic> result() async {
        expect(
          await messages.moveNext().timeout(const Duration(seconds: 5)),
          isTrue,
        );
        return jsonDecode(utf8.decode(messages.current as List<int>));
      }

      const success = {'status': 200, 'body': 'b2s=', 'id': 7};
      expect(await result(), success);
      socket.add([1]);
      expect(await result(), {'error': 'request_failed', 'id': 7});
      socket.add([2]);
      expect(await result(), success);
      final session = realtime.supervisor.world('$player/$tid')!;
      expect(session.capacity, 2);
      expect((session.instance.module as WasmWorldAuthority).config.tickHz, 0);
      await expectLater(join(guest: true), rejected);
      expect(calls, 3);
    },
  );

  test('production startup requires containment before listening', () async {
    final env = {
      'WORKER_WASM_HOST': _hostBinary(),
      'WORKER_PRODUCTION': 'true',
      'REALTIME_ALLOWED_ORIGINS': 'https://games.example.org',
      'PLAY_TICKET_SECRET': 't' * 32,
      'WORKER_MAX_HTTP_WORLDS': '0',
    };
    for (final invalid in [
      {'WORKER_ALLOW_PRIVATE_NETWORK': 'true'},
      {'WORKER_ALLOW_INLINE_WASM': 'true'},
      {'WORKER_MAX_HTTP_WORLDS': 'bad'},
    ]) {
      expect(() => MultiplayerRuntime({...env, ...invalid}), throwsFormatException);
    }
    final runtime = MultiplayerRuntime(env);
    addTearDown(runtime.close);
    expect(
      () => runtime.wasmHostPool.acquire(isolated: true),
      throwsA(isA<WorldException>()),
    );
    final opening = runtime.start(InternetAddress.loopbackIPv4, 0, 0);
    if (Platform.isLinux) {
      expect((await opening).worlds, greaterThan(0));
    } else {
      await expectLater(opening, throwsA(isA<WasmFailure>()));
    }
  });

  test('HTTP rooms never share or reuse a process with other rooms', () async {
    final pool = WasmHostPool(
      _hostBinary(),
      processes: 1,
      maxInstancesTotal: 3,
      maxHttpWorlds: 2,
    );
    addTearDown(pool.close);
    final shared = pool.acquire();
    final first = pool.acquire(isolated: true);
    final second = pool.acquire(isolated: true);
    expect(first, isNot(same(shared)));
    expect(second, isNot(same(first)));
    expect(first.maxInstances, 1);
    expect(first.requireSandbox, isTrue);
    expect(() => pool.acquire(), throwsA(isA<WorldException>()));
    await pool.release(shared);
    expect(() => pool.acquire(isolated: true), throwsA(isA<WorldException>()));
    if (Platform.isLinux) {
      await first.start();
    } else {
      await expectLater(first.start(), throwsA(isA<WasmFailure>()));
    }
    await pool.release(first);
    await expectLater(first.start(), throwsA(isA<WasmFailure>()));
    final next = pool.acquire(isolated: true);
    expect(next, isNot(same(first)));
    await pool.release(next);
    await pool.release(second);
  });

  test(
    'HTTP retries stop at the local budget and recover next minute',
    () async {
      final host = WasmHost(_hostBinary());
      addTearDown(host.close);
      await host.openInstance(
        1,
        File('test/fixtures/http.wasm').readAsBytesSync(),
        http: [
          {
            'module': 'http.wasm',
            'method': 'GET',
            'url': 'https://api.example.org/',
          },
        ],
      );
      var now = 1000, requests = 0;
      final room = WasmWorldAuthority(
        host: host,
        instanceId: 1,
        worldKey: 'quota',
        config: const WasmWorldConfig(capacity: 1, tickHz: 0),
        nowEpochMs: () => now,
        http: (_, _) async {
          requests++;
          return {'status': 200, 'body': '', 'private': 'do not forward'};
        },
      );
      addTearDown(room.closeHostInstance);
      final sink = _RecordingSink();
      room.attachSink(sink);
      room.onJoin(1, 'player');
      for (var i = 1; i <= 60; i++) {
        await _waitFor(() => sink.binaries.length == i);
        room.onInput(1, Uint8List(1));
      }
      await _waitFor(() => sink.binaries.length == 61);
      expect(requests, 60);
      expect(jsonDecode(utf8.decode(sink.binaries.last)), {
        'id': 7,
        'error': 'rate_limited',
      });
      now += 60000;
      room.onInput(1, Uint8List(1));
      await _waitFor(() => sink.binaries.length == 62);
      expect(requests, 61);
      expect(jsonDecode(utf8.decode(sink.binaries.last)), {
        'id': 7,
        'status': 200,
        'body': '',
      });
    },
  );

  test(
    'HTTP completion wakes only the issuing room and carries the request ID',
    () async {
      final host = WasmHost(_hostBinary());
      addTearDown(host.close);
      final wasm = File('test/fixtures/http.wasm').readAsBytesSync();
      final rule = {
        'module': 'http.wasm',
        'method': 'GET',
        'url': 'https://api.example.org/',
      };
      final pending = Completer<Map<String, Object?>>();
      final sinks = <_RecordingSink>[];
      for (final id in [1, 2]) {
        await host.openInstance(id, wasm, http: [rule]);
        final room = WasmWorldAuthority(
          host: host,
          instanceId: id,
          worldKey: 'room$id',
          config: const WasmWorldConfig(capacity: 2, tickHz: 0),
          http: (index, body) async {
            expect(index, 0);
            expect(body, isNull);
            return id == 1 ? pending.future : {'status': 201, 'body': ''};
          },
        );
        final sink = _RecordingSink();
        sinks.add(sink);
        room.attachSink(sink);
        room.onJoin(1, 'did:plc:player');
        addTearDown(room.closeHostInstance);
      }
      await _waitFor(() => sinks[1].binaries.isNotEmpty);
      expect(sinks.first.binaries, isEmpty);
      pending.complete({'status': 200, 'body': 'aGk='});
      await _waitFor(() => sinks.first.binaries.isNotEmpty);
      expect(jsonDecode(utf8.decode(sinks.first.binaries.single)), {
        'id': 7,
        'status': 200,
        'body': 'aGk=',
      });
      expect(jsonDecode(utf8.decode(sinks[1].binaries.single))['status'], 201);
    },
  );

  test(
    'slot reuse clears input queued before the previous player left',
    () async {
      final host = WasmHost(_hostBinary());
      addTearDown(host.close);
      await host.openInstance(
        1,
        File('test/fixtures/echo.wasm').readAsBytesSync(),
      );
      final authority = WasmWorldAuthority(
        host: host,
        instanceId: 1,
        worldKey: 'slot-reuse',
        config: const WasmWorldConfig(capacity: 1, tickHz: 10),
      );
      addTearDown(authority.closeHostInstance);
      final sink = _RecordingSink();
      authority.attachSink(sink);

      authority.onJoin(1, 'first');
      authority.onInput(1, Uint8List.fromList([0xff]));
      authority.onLeave(1);
      authority.onJoin(1, 'next');
      authority.update(0.1);
      await _waitFor(() => sink.binaries.isNotEmpty);
      expect(sink.binaries.single, utf8.encode('next'));

      authority.onInput(1, Uint8List.fromList([0xfe]));
      authority.update(0.1);
      await _waitFor(() => sink.binaries.length == 2);
      expect(sink.binaries.last, [0xfe]);
    },
  );

  test(
    'event-driven Wasm world (tickHz: 0) wakes on join and input with zero idle ticks',
    () async {
      final env = await startRealtime(tickHz: 0);
      addTearDown(() async {
        await env.server.close(force: true);
        await env.realtime.close();
      });

      final invite = WorldInvite.forWorld(
        nodeUrl: env.base,
        worldKey: 'did:plc:wasmhost/3k2a222222222',
      );
      final client = await Devolve.node(env.base.toString()).worlds.join(invite);
      addTearDown(client.close);

      final texts = <String>[];
      final sub = client.messages.map(utf8.decode).listen(texts.add);
      addTearDown(sub.cancel);

      // JOIN invokes counter.wasm once -> emits "1".
      await _waitFor(() => texts.contains('1'));

      // Waiting 300ms with tickHz == 0 must NOT invoke Wasm again.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(texts.last, '1');

      // Sending a text message invokes counter.wasm -> emits "2".
      client.sendBytes(utf8.encode(jsonEncode({'move': 'e2e4'})));
      await _waitFor(() => texts.last == '2');
    },
  );

  test(
    'ticking Wasm world (tickHz: 10) advances automatically on periodic ticks',
    () async {
      final env = await startRealtime(tickHz: 10);
      addTearDown(() async {
        await env.server.close(force: true);
        await env.realtime.close();
      });

      final invite = WorldInvite.forWorld(
        nodeUrl: env.base,
        worldKey: 'did:plc:wasmhost/3k2a222222222',
      );
      final client = await Devolve.node(env.base.toString()).worlds.join(invite);
      addTearDown(client.close);

      final texts = <String>[];
      final sub = client.messages.map(utf8.decode).listen(texts.add);
      addTearDown(sub.cancel);

      await _waitFor(() {
        if (texts.isEmpty) return false;
        final n = int.tryParse(texts.last);
        return n != null && n >= 3;
      });
    },
  );

  test(
    'authenticatePlayer passes verified DID as raw UTF-8 JOIN payload and rejects unauthorized',
    () async {
      final echoWasm = File('test/fixtures/echo.wasm').readAsBytesSync();
      const hostDid = 'did:plc:wasmhost';
      const tid = '3k2a222222222';
      final wasmFactory = WasmAuthorityFactory(
        host: host,
        loadModule: (_) async => echoWasm,
      );
      final realtime = RealtimeServer(
        worldBuilder: wasmFactory.build,
        authenticatePlayer: (request) {
          final tok = request.uri.queryParameters['auth'];
          if (tok == 'valid-alice') return 'did:plc:aliceverified';
          throw const WorldException('unauthorized', 'valid auth required');
        },
        fetchWorldRecord: (did, rkey) async => did == hostDid && rkey == tid
            ? {
                'game': 'at://$hostDid/gg.devolve.game.catalog/$tid',
                'capacity': 4,
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(hours: 1))
                    .toIso8601String(),
                'config': {'capacity': 4, 'tickHz': 0},
              }
            : null,
      );
      final server = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() async {
        await server.close(force: true);
        await realtime.close();
      });
      server.listen((request) async {
        if (!await realtime.handle(request)) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
        }
      });

      // Missing auth -> rejected with 401 before WebSocket upgrade.
      final badInvite = WorldInvite(
        url: Uri.parse('ws://127.0.0.1:${server.port}/play/$hostDid/$tid'),
      );
      await expectLater(
        Devolve.node('http://127.0.0.1:${server.port}').worlds.join(badInvite),
        throwsA(isA<WebSocketException>()),
      );

      // Valid auth -> echo.wasm receives verified DID directly on JOIN(1).
      final goodInvite = WorldInvite(
        url: Uri.parse(
          'ws://127.0.0.1:${server.port}/play/$hostDid/$tid?auth=valid-alice',
        ),
      );
      final client = await Devolve.node(
        'http://127.0.0.1:${server.port}',
      ).worlds.join(goodInvite);
      addTearDown(client.close);

      final texts = <String>[];
      final sub = client.messages.map(utf8.decode).listen(texts.add);
      addTearDown(sub.cancel);

      await _waitFor(() => texts.contains('did:plc:aliceverified'));
      expect(texts.last, 'did:plc:aliceverified');
    },
  );

  test(
    'PdsWasmModuleLoader verifies manifest, CID, SHA-256, rejects inline by default, and caches in LRU',
    () async {
      final realCid = fileCid(counterWasm);
      var blobFetches = 0;
      final fakePds = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => fakePds.close(force: true));
      fakePds.listen((request) async {
        if (request.uri.path == '/xrpc/com.atproto.repo.getRecord') {
          final col = request.uri.queryParameters['collection'];
          final rkey = request.uri.queryParameters['rkey'];
          if (col == 'gg.devolve.game.catalog' && rkey == 'chess') {
            request.response.statusCode = 200;
            request.response.write(
              jsonEncode({
                'value': {
                  'build':
                      'at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.build/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
                },
              }),
            );
            await request.response.close();
            return;
          }
          if (col == 'gg.devolve.game.build' &&
              rkey == 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb') {
            request.response.statusCode = 200;
            request.response.write(
              jsonEncode({
                'value': {
                  'entry': 'index.html',
                  'worker': {
                    'module': 'worker.wasm',
                    'abi': 1,
                    'operations': <String, dynamic>{},
                  },
                  'files': [
                    {
                      'path': 'worker.wasm',
                      'blob': {
                        r'$type': 'blob',
                        'ref': {r'$link': realCid},
                      },
                    },
                    {
                      'path': 'assets/other.bin',
                      'blob': {
                        r'$type': 'blob',
                        'ref': {r'$link': 'bafkreinonworker'},
                      },
                    },
                  ],
                },
              }),
            );
            await request.response.close();
            return;
          }
        }
        if (request.uri.path == '/xrpc/com.atproto.sync.getBlob' &&
            request.uri.queryParameters['did'] ==
                'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa' &&
            request.uri.queryParameters['cid'] == realCid) {
          blobFetches++;
          request.response.statusCode = 200;
          request.response.add(counterWasm);
          await request.response.close();
          return;
        }
        request.response.statusCode = 404;
        await request.response.close();
      });

      final loader = PdsWasmModuleLoader(
        defaultPdsOrigin: 'http://127.0.0.1:${fakePds.port}',
        plcDirectoryUrl: 'http://127.0.0.1:${fakePds.port}',
        allowPrivateNetwork: true,
      );
      addTearDown(loader.close);

      await expectLater(
        () => loader.load({'module': base64Encode(counterWasm)}),
        throwsFormatException,
      );

      final sha = crypto.sha256.convert(counterWasm).toString();
      final cfg = {
        'game':
            'at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/chess',
        'blob': realCid,
        'sha256': sha,
      };
      final first = await loader.load(cfg);
      final second = await loader.load(cfg);
      expect(first, counterWasm);
      expect(second, counterWasm);
      expect(blobFetches, 1);
      expect(loader.cacheSize, 1);

      await expectLater(
        () => loader.load({
          'game':
              'at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/chess',
          'blob': 'bafkreiundeclared',
        }),
        throwsFormatException,
      );
      await expectLater(
        () => loader.load({
          'game':
              'at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/chess',
          'blob': 'bafkreinonworker',
        }),
        throwsFormatException,
      );
    },
  );

  test(
    'WasmAuthorityFactory restores world state via on_restore and wakes on RECONNECT(4)',
    () async {
      final echoWasm = File('test/fixtures/echo.wasm').readAsBytesSync();
      const hostDid = 'did:plc:wasmhost';
      const tid = '3k2a222222222';
      final persistence = _MemoryPersistence(
        initial: {
          'g/did:plc:pub1/chess|$hostDid/$tid': RestoredWorldState(
            bytes: Uint8List.fromList(utf8.encode('{"fen":"startpos"}')),
            isBinary: false,
          ),
        },
      );
      final wasmFactory = WasmAuthorityFactory(
        host: host,
        loadModule: (_) async => echoWasm,
        persistence: persistence,
      );
      final realtime = RealtimeServer(
        worldBuilder: wasmFactory.build,
        authenticatePlayer: (req) =>
            req.uri.queryParameters['did'] ?? 'did:plc:a',
        fetchWorldRecord: (did, rkey) async => did == hostDid && rkey == tid
            ? {
                'game': 'at://did:plc:pub1/gg.devolve.game.catalog/chess',
                'capacity': 4,
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(hours: 1))
                    .toIso8601String(),
                'config': {
                  'game': 'at://did:plc:pub1/gg.devolve.game.catalog/chess',
                  'capacity': 4,
                  'tickHz': 0,
                },
              }
            : null,
      );
      final server = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() async {
        await server.close(force: true);
        await realtime.close();
      });
      server.listen((request) async {
        if (!await realtime.handle(request)) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
        }
      });

      final alice = await Devolve.node('http://127.0.0.1:${server.port}').worlds.join(
        WorldInvite(
          url: Uri.parse(
            'ws://127.0.0.1:${server.port}/play/$hostDid/$tid?did=did:plc:alice',
          ),
        ),
      );
      addTearDown(alice.close);
      final bob = await Devolve.node('http://127.0.0.1:${server.port}').worlds.join(
        WorldInvite(
          url: Uri.parse(
            'ws://127.0.0.1:${server.port}/play/$hostDid/$tid?did=did:plc:bob',
          ),
        ),
      );
      addTearDown(bob.close);

      final aliceTexts = <String>[];
      final bobTexts = <String>[];
      final s1 = alice.messages.map(utf8.decode).listen(aliceTexts.add);
      final s2 = bob.messages.map(utf8.decode).listen(bobTexts.add);
      addTearDown(s1.cancel);
      addTearDown(s2.cancel);

      await _waitFor(() => aliceTexts.contains('did:plc:bob'));
      aliceTexts.clear();
      bobTexts.clear();

      // Drop Alice's connection and let her auto-reconnect -> RECONNECT(4)
      // wakes echo.wasm on tickHz: 0 and unicasts restored '{"fen":"startpos"}'
      // ONLY to Alice (slot 1), not Bob (slot 2).
      alice.dropConnection();
      await _waitFor(() => aliceTexts.contains('{"fen":"startpos"}'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(bobTexts, isEmpty);
    },
  );

  test(
    'binary-physics.wasm streams raw 16-byte binary frames at offset 0, supports targets_mask unicast, kick_mask 1008 eviction, checkpoints, and ATProto records',
    () async {
      final binWasm = File(
        'test/fixtures/binary-physics.wasm',
      ).readAsBytesSync();
      const hostDid = 'did:plc:wasmhost';
      const tid = '3k2a444444444';
      final persistence = _MemoryPersistence();
      final wasmFactory = WasmAuthorityFactory(
        host: host,
        loadModule: (_) async => binWasm,
        persistence: persistence,
      );
      final realtime = RealtimeServer(
        worldBuilder: wasmFactory.build,
        requirePlayTicket: false,
        fetchWorldRecord: (did, rkey) async => did == hostDid && rkey == tid
            ? {
                'game': 'at://did:plc:pub1/gg.devolve.game.catalog/phys',
                'capacity': 4,
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(hours: 1))
                    .toIso8601String(),
                'config': {
                  'game': 'at://did:plc:pub1/gg.devolve.game.catalog/phys',
                  'capacity': 4,
                  'tickHz': 0,
                },
              }
            : null,
      );
      final server = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() async {
        await server.close(force: true);
        await realtime.close();
      });
      server.listen((request) async {
        if (!await realtime.handle(request)) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
        }
      });

      final base = Uri.parse('http://127.0.0.1:${server.port}');
      final c1 = await Devolve.node(base.toString()).worlds.join(
        WorldInvite.forWorld(nodeUrl: base, worldKey: '$hostDid/$tid', route: 'wasm'),
      );
      addTearDown(c1.close);
      final c2 = await Devolve.node(base.toString()).worlds.join(
        WorldInvite.forWorld(nodeUrl: base, worldKey: '$hostDid/$tid', route: 'wasm'),
      );
      addTearDown(c2.close);

      final bin1 = <Uint8List>[];
      final bin2 = <Uint8List>[];
      final sub1 = c1.messages.listen(bin1.add);
      final sub2 = c2.messages.listen(bin2.add);
      addTearDown(sub1.cancel);
      addTearDown(sub2.cancel);

      // Send raw binary [f32 dx = 5.5] -> Wasm updates x = 5.5, emits
      // SEND | CHECKPOINT_BYTES with raw 16 bytes at offset 0 (no 0x44 header).
      final dxBytes = Uint8List(4);
      ByteData.sublistView(dxBytes).setFloat32(0, 5.5, Endian.little);
      c1.sendBytes(dxBytes);

      await _waitFor(() {
        if (bin1.isEmpty) return false;
        final last = bin1.last;
        if (last.length != 16) return false;
        return (ByteData.sublistView(last).getFloat32(0, Endian.little) - 5.5)
                .abs() <
            0.01;
      });
      final view = ByteData.sublistView(bin1.last);
      expect(bin1.last.length, 16);
      expect(view.getFloat32(0, Endian.little), closeTo(5.5, 0.01));
      expect(view.getInt32(8, Endian.little), 1); // slot 1
      expect(persistence.checkpoints, isNotEmpty);
      expect(persistence.states.keys, ['g/did:plc:pub1/phys|$hostDid/$tid']);

      // Unicast test: [0x01, 0x01] -> binary-physics.wasm sets targets_mask = slot 1 only.
      bin1.clear();
      bin2.clear();
      c1.sendBytes(Uint8List.fromList([1, 1]));
      await _waitFor(() => bin1.isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(bin2, isEmpty);

      // A one-byte INPUT command emits WRITE_RECORDS (0x04).
      c1.sendBytes(Uint8List.fromList([3]));
      await _waitFor(
        () => persistence.writes.any(
          (w) => w['collection'] == 'com.example.physics.finish',
        ),
      );
      expect(persistence.recordWorldKeys, ['$hostDid/$tid']);

      // Kick test: [0x02, 0x02] -> binary-physics.wasm sets kick_mask bit for slot 2.
      c1.sendBytes(Uint8List.fromList([2, 2]));
      await _waitFor(() => c2.closed);
      expect(c2.connected, isFalse);
    },
  );

  test(
    'WasmHostPool + 64-player tick batching + on_restore and on_close flush',
    () async {
      final binWasm = File(
        'test/fixtures/binary-physics.wasm',
      ).readAsBytesSync();
      final pool = WasmHostPool(
        _hostBinary(),
        processes: 2,
        maxInstancesTotal: 16,
      );
      addTearDown(pool.close);
      expect(pool.size, 2);

      // Seed initial binary state with x = 10.0 so on_restore loads it.
      final seed = Uint8List(16);
      ByteData.sublistView(seed).setFloat32(0, 10.0, Endian.little);
      final persistence = _MemoryPersistence(
        initial: {
          'g/did:plc:pub1/phys64|did:plc:wasmhost/3k2a555555555':
              RestoredWorldState(bytes: seed, isBinary: true),
        },
      );
      final factory = WasmAuthorityFactory(
        pool: pool,
        loadModule: (_) async => binWasm,
        persistence: persistence,
      );
      final built = await factory.build('did:plc:wasmhost/3k2a555555555', {
        'capacity': 64,
        'tickHz': 60,
        'game': 'at://did:plc:pub1/gg.devolve.game.catalog/phys64',
      });
      final auth = built.instance.module as WasmWorldAuthority;
      final sink = _RecordingSink();
      auth.attachSink(sink);

      // Seat 64 slots and queue 1.0 dx input from every single slot in one tick window.
      final one = Uint8List(4);
      ByteData.sublistView(one).setFloat32(0, 1.0, Endian.little);
      for (var slot = 1; slot <= 64; slot++) {
        auth.onJoin(slot, 'p$slot');
        auth.onInput(slot, one);
      }

      // Single 60 Hz tick flushes all 64 JOINs + 64 INPUTs in one on_step call.
      auth.update(1 / 60);
      await _waitFor(() {
        if (sink.binaries.isEmpty) return false;
        final last = sink.binaries.last;
        if (last.length < 16) return false;
        final x = ByteData.sublistView(last).getFloat32(0, Endian.little);
        return (x - 74.0).abs() < 0.01; // 10.0 restored + 64 * 1.0
      });
      expect(
        ByteData.sublistView(sink.binaries.last).getFloat32(0, Endian.little),
        closeTo(74.0, 0.01),
      );

      // Closing invokes on_close(now_ms) and flushes binary checkpoint bytes.
      final writesBeforeClose = persistence.checkpoints.length;
      await built.instance.close();
      await built.onDispose?.call();
      expect(persistence.checkpoints.length, greaterThan(writesBeforeClose));
      final flushedBytes = persistence.checkpoints.last;
      expect(
        ByteData.sublistView(flushedBytes).getFloat32(0, Endian.little),
        closeTo(74.0, 0.01),
      );
    },
  );

  test(
    'hitting WasmHost maxInstances returns HTTP 503 server_busy while active worlds keep running',
    () async {
      final limitedHost = WasmHost(_hostBinary(), maxInstances: 1);
      addTearDown(limitedHost.close);

      const hostDid = 'did:plc:wasmhost';
      final wasmFactory = WasmAuthorityFactory(
        host: limitedHost,
        loadModule: (_) async => counterWasm,
      );
      final realtime = RealtimeServer(
        requirePlayTicket: false,
        worldBuilder: wasmFactory.build,
        fetchWorldRecord: (did, rkey) async => did == hostDid
            ? {
                'game': 'at://$hostDid/gg.devolve.game.catalog/$rkey',
                'capacity': 4,
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(hours: 1))
                    .toIso8601String(),
                'config': {'capacity': 4, 'tickHz': 0},
              }
            : null,
      );
      final server = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() async {
        await server.close(force: true);
        await realtime.close();
      });
      server.listen((request) async {
        if (!await realtime.handle(request)) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
        }
      });

      final base = Uri.parse('http://127.0.0.1:${server.port}');
      final first = await Devolve.node(base.toString()).worlds.join(
        WorldInvite.forWorld(nodeUrl: base, worldKey: '$hostDid/3k2a222222222'),
      );
      addTearDown(first.close);

      final texts = <String>[];
      final sub = first.messages.map(utf8.decode).listen(texts.add);
      addTearDown(sub.cancel);
      await _waitFor(() => texts.contains('1'));

      // Second world hits maxInstances: 1 -> HTTP 503 server_busy (not 404).
      final httpClient = HttpClient();
      addTearDown(() => httpClient.close(force: true));
      final req = await httpClient.getUrl(
        base.resolve('/play/$hostDid/3k2a333333333'),
      );
      req.headers.set('Connection', 'Upgrade');
      req.headers.set('Upgrade', 'websocket');
      req.headers.set('Sec-WebSocket-Version', '13');
      req.headers.set('Sec-WebSocket-Key', 'dGhlIHNhbXBsZSBub25jZQ==');
      final res = await req.close();
      final body =
          jsonDecode(await utf8.decoder.bind(res).join())
              as Map<String, dynamic>;
      expect(res.statusCode, 503);
      expect((body['error'] as Map)['code'], 'server_busy');

      // First world continues working normally.
      first.sendBytes(utf8.encode(jsonEncode({'move': 'e2e4'})));
      await _waitFor(() => texts.last == '2');
    },
  );

  test(
    'RealtimeServer requires a valid PlayTicket by default (requirePlayTicket: true)',
    () async {
      final echoWasm = File('test/fixtures/echo.wasm').readAsBytesSync();
      const hostDid = 'did:plc:wasmhost';
      const tid = '3k2a222222222';
      const ticketSecret = '0123456789abcdef0123456789abcdef';
      final signer = PlayTicketSigner(ticketSecret);
      final wasmFactory = WasmAuthorityFactory(
        host: host,
        loadModule: (_) async => echoWasm,
      );
      final realtime = RealtimeServer(
        worldBuilder: wasmFactory.build,
        playTicketSigner: signer,
        fetchWorldRecord: (did, rkey) async => did == hostDid && rkey == tid
            ? {
                'game': 'at://$hostDid/gg.devolve.game.catalog/$tid',
                'capacity': 4,
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(hours: 1))
                    .toIso8601String(),
                'config': {'capacity': 4, 'tickHz': 0},
              }
            : null,
      );
      expect(realtime.requirePlayTicket, isTrue);

      final server = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() async {
        await server.close(force: true);
        await realtime.close();
      });
      server.listen((request) async {
        if (!await realtime.handle(request)) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
        }
      });

      final unticketed = WorldInvite(
        url: Uri.parse('ws://127.0.0.1:${server.port}/play/$hostDid/$tid'),
      );
      await expectLater(
        Devolve.node('http://127.0.0.1:${server.port}').worlds.join(unticketed),
        throwsA(isA<WebSocketException>()),
      );

      final ticket = signer.issue(
        did: 'did:plc:ticketedplayer0000000000',
        hostDid: hostDid,
        tid: tid,
      );
      final ticketed = WorldInvite(
        url: Uri.parse(
          'ws://127.0.0.1:${server.port}/play/$hostDid/$tid?ticket=$ticket',
        ),
      );
      final client = await Devolve.node(
        'http://127.0.0.1:${server.port}',
      ).worlds.join(ticketed);
      addTearDown(client.close);

      final texts = <String>[];
      final sub = client.messages.map(utf8.decode).listen(texts.add);
      addTearDown(sub.cancel);
      await _waitFor(() => texts.contains('did:plc:ticketedplayer0000000000'));
    },
  );

  test(
    'config.init invokes on_init (JSON and binary \$bytes) before on_restore overlays saved state',
    () async {
      final echoWasm = File('test/fixtures/echo.wasm').readAsBytesSync();
      const scope = 'g/did:plc:pub1/chess';
      const worldKey = 'did:plc:alice/3k2ainittest0';

      // 1. JSON config.init with no saved state -> on_init seeds initial state.
      final freshFactory = WasmAuthorityFactory(
        host: host,
        loadModule: (_) async => echoWasm,
        persistence: _MemoryPersistence(),
      );
      final freshBuilt = await freshFactory.build(worldKey, {
        'game': 'at://did:plc:pub1/gg.devolve.game.catalog/chess',
        'capacity': 2,
        'tickHz': 0,
        'init': {'timeControl': '300+3', 'white': 'did:plc:alice'},
      });
      final freshAuth = freshBuilt.instance.module as WasmWorldAuthority;
      addTearDown(freshAuth.closeHostInstance);
      final freshSink = _RecordingSink();
      freshAuth.attachSink(freshSink);
      // RECONNECT has 0 payload bytes, so echo.wasm emits its seeded buffer.
      freshAuth.onReconnect(1);
      await _waitFor(() => freshSink.binaries.isNotEmpty);
      expect(jsonDecode(utf8.decode(freshSink.binaries.single)), {
        'timeControl': '300+3',
        'white': 'did:plc:alice',
      });

      // 2. Binary config.init ({"$bytes": ...}) passes raw decoded bytes.
      final rawSeed = Uint8List.fromList([0xca, 0xfe, 0xba, 0xbe]);
      final binBuilt = await freshFactory.build('did:plc:alice/3k2abinary000', {
        'game': 'at://did:plc:pub1/gg.devolve.game.catalog/chess',
        'capacity': 2,
        'tickHz': 0,
        'init': {r'$bytes': base64Encode(rawSeed)},
      });
      final binAuth = binBuilt.instance.module as WasmWorldAuthority;
      addTearDown(binAuth.closeHostInstance);
      final binSink = _RecordingSink();
      binAuth.attachSink(binSink);
      binAuth.onReconnect(1);
      await _waitFor(() => binSink.binaries.isNotEmpty);
      expect(binSink.binaries.single, rawSeed);

      // 3. When a saved checkpoint exists, on_init runs FIRST and on_restore
      //    runs SECOND so restored state is never clobbered by config.init.
      final restoredPersistence = _MemoryPersistence(
        initial: {
          '$scope|$worldKey': RestoredWorldState(
            bytes: Uint8List.fromList(utf8.encode('{"ply":42}')),
            isBinary: false,
          ),
        },
      );
      final restoredFactory = WasmAuthorityFactory(
        host: host,
        loadModule: (_) async => echoWasm,
        persistence: restoredPersistence,
      );
      final restoredBuilt = await restoredFactory.build(worldKey, {
        'game': 'at://did:plc:pub1/gg.devolve.game.catalog/chess',
        'capacity': 2,
        'tickHz': 0,
        'init': {'ply': 0},
      });
      final restoredAuth = restoredBuilt.instance.module as WasmWorldAuthority;
      addTearDown(restoredAuth.closeHostInstance);
      final restoredSink = _RecordingSink();
      restoredAuth.attachSink(restoredSink);
      restoredAuth.onReconnect(1);
      await _waitFor(() => restoredSink.binaries.isNotEmpty);
      expect(jsonDecode(utf8.decode(restoredSink.binaries.single)), {
        'ply': 42,
      });
    },
  );

  test(
    'FLAG_WAKE schedules event-driven deadline steps, survives non-WAKE steps, and supports cancellation',
    () async {
      final timingWasm = File('test/fixtures/timing.wasm').readAsBytesSync();
      var nowMs = 1_796_814_000_000;
      var monoUs = 0;
      final factory = WasmAuthorityFactory(
        host: host,
        loadModule: (_) async => timingWasm,
        nowEpochMs: () => nowMs,
        nowMonotonicUs: () => monoUs += 100,
      );
      final built = await factory.build('did:plc:alice/3k2awaketest0', {
        'game': 'at://did:plc:pub1/gg.devolve.game.catalog/chess',
        'capacity': 2,
        'tickHz': 0,
      });
      final auth = built.instance.module as WasmWorldAuthority;
      addTearDown(auth.closeHostInstance);
      final sink = _RecordingSink();
      auth.attachSink(sink);

      Uint8List wakeCommand(int targetMs) {
        final cmd = Uint8List(9);
        cmd[0] = 0x57; // 'W'
        final view = ByteData.sublistView(cmd);
        view.setUint32(1, targetMs & 0xffffffff, Endian.little);
        view.setUint32(
          5,
          (targetMs ~/ 0x100000000) & 0xffffffff,
          Endian.little,
        );
        return cmd;
      }

      // 1. Arm wake for nowMs + 45ms.
      final deadline = nowMs + 45;
      auth.onInput(1, wakeCommand(deadline));
      await _waitFor(() => sink.binaries.length == 1);

      // 2. Send an unrelated 1-byte input before the deadline (returns SEND
      //    without FLAG_WAKE) -> must NOT cancel the armed deadline.
      nowMs += 10;
      auth.onInput(1, Uint8List.fromList([0x01]));
      await _waitFor(() => sink.binaries.length == 2);

      // Advance fake epoch past deadline so when the Dart timer fires,
      // _nextNowMs() >= deadline triggers the empty-batch wake step.
      nowMs = deadline + 5;
      await _waitFor(() => sink.binaries.length == 3);
      // Empty event batch -> timing.wasm outputs just the 8-byte [u64 now_ms].
      expect(sink.binaries.last.length, 8);
      final wakeView = ByteData.sublistView(sink.binaries.last);
      final firedAt =
          wakeView.getUint32(4, Endian.little) * 0x100000000 +
          wakeView.getUint32(0, Endian.little);
      expect(firedAt, deadline + 5);

      // 3. Arm wake and immediately cancel with wake_at_ms = 0.
      sink.binaries.clear();
      final cancelledDeadline = nowMs + 40;
      auth.onInput(1, wakeCommand(cancelledDeadline));
      await _waitFor(() => sink.binaries.length == 1);
      auth.onInput(1, wakeCommand(0));
      await _waitFor(() => sink.binaries.length == 2);
      nowMs = cancelledDeadline + 50;
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(sink.binaries.length, 2);
    },
  );
}

class _RecordingSink implements WorldSink {
  final binaries = <Uint8List>[];
  final kicks = <int>[];

  @override
  void send(Uint8List bytes, {SlotMask targets = SlotMask.all}) {
    binaries.add(bytes);
  }

  @override
  void kick(int slot, [String reason = 'Removed by authority']) {
    kicks.add(slot);
  }
}

class _MemoryPersistence implements WasmWorldPersistence {
  _MemoryPersistence({Map<String, RestoredWorldState>? initial})
    : states = {...?initial};

  @override
  Future<void> ensureGameAuthority(String scope) async {}

  final Map<String, RestoredWorldState> states;
  final List<Uint8List> checkpoints = [];
  final List<Map<String, dynamic>> writes = [];
  final List<String> recordWorldKeys = [];

  @override
  Future<RestoredWorldState?> loadWorldState(
    String scope,
    String worldKey,
  ) async => states['$scope|$worldKey'];

  @override
  Future<void> saveCheckpoint(
    String scope,
    String worldKey,
    Uint8List bytes, {
    bool isBinary = true,
    bool flush = false,
  }) async {
    final copy = Uint8List.fromList(bytes);
    checkpoints.add(copy);
    states['$scope|$worldKey'] = RestoredWorldState(
      bytes: copy,
      isBinary: isBinary,
    );
  }

  @override
  Future<void> writeRecords(
    String scope,
    String worldKey,
    List<Map<String, dynamic>> records, {
    bool flush = false,
  }) async {
    recordWorldKeys.add(worldKey);
    writes.addAll(records);
  }
}

Future<void> _waitFor(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for condition');
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}
