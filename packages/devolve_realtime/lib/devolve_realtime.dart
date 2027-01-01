/// Native authoritative realtime world runtime for Devolve.
///
/// Re-exports the world engine and provides the `dart:io`
/// WebSocket server, multi-world supervisor, admission gates, and stateless
/// PDS-backed [RealtimeServer].
library;

export 'engine.dart';

export 'src/bounded_websocket.dart';
export 'src/listener_gates.dart';
export 'src/play_ticket.dart';
export 'src/realtime_server.dart';
export 'src/safe_http.dart';
export 'src/server_socket_connection.dart';
export 'src/world_server.dart';
export 'src/world_supervisor.dart';
export 'src/agent_relay.dart';

export 'src/runtime_sampler.dart'
    show
        RuntimeSampler,
        nextRuntimeSampleBoundary,
        runtimeDay,
        runtimeSampleVersion;
