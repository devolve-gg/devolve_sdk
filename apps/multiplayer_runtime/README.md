# Hosting Devolve Wasm workers & realtime worlds

The Multiplayer Runtime hosts live multiplayer worlds (`RealtimeServer` — relay, 20 Hz `ReactPhysics3D`, and Wasm authorities), the coding-agent MCP relay (`AgentRelay`), Wasm ABI validation (`/validate`), and an in-memory moderation snapshot. Build with `docker build -f apps/multiplayer_runtime/Dockerfile .` from the repository root.

The Dart service owns HTTP/WebSocket transport and live world state. It reads published records directly from the PDS and sends writes to the authority service. Its child process `devolve-wasm-host` embeds Wasmtime through the Rust crate to validate the worker ABI (`world` and float-free `rules`) and enforce fuel, memory, table, and import limits. Each active Wasm world keeps its own isolated store in the child process, which inherits no service credentials.

Production startup and HTTP-enabled rooms require the Linux seccomp host on x86-64 or ARM64. Every HTTP-enabled room gets a dedicated process with no socket creation, file opens or child processes. Configure exact worker-to-game assignments on the authority before enabling [outbound HTTP](../../docs/content/reference/worker-abi.md#calling-an-external-http-service). See [self-hosting](../../docs/content/_self-hosting/self-hosting.md#game-authority-and-moderation-services) for setup.

## Environment variables

| Setting | Purpose |
| --- | --- |
| `WORKER_EXECUTOR_TOKEN` | Bearer secret of at least 32 characters for operator tools calling `POST /validate` |
| `PLAY_TICKET_SECRET` | Shared HMAC secret (at least 32 characters in production) matching `appview` for signed play tickets |
| `REALTIME_REQUIRE_PLAY_TICKET` | Require a valid `PlayTicket` on every `/play/<hostDid>/<tid>` WebSocket join (`true` by default; setting `false` logs a startup warning and triggers a warning in `devolve-operator health`) |
| `WORKER_AUTHORITY_URL`, `WORKER_AUTHORITY_TOKEN` | Authority service HTTPS origin and worker bearer for provisioning, record writes and explicitly assigned HTTP grants |
| `WORKER_MAX_HTTP_WORLDS` | Maximum concurrent HTTP-enabled rooms within the Wasm instance budget. Defaults to 16. Set to 0 to disable these rooms. |
| `WORKER_MODERATION_URL`, `WORKER_MODERATION_TOKEN` | Moderation service HTTPS origin and read token |
| `WORKER_PLC_DIRECTORY`, `WORKER_AUTHORITY_PDS` | PLC directory for DID resolution and fallback PDS for public reads |
| `REALTIME_ALLOWED_ORIGINS` | Comma-separated allowed WebSocket/HTTP `Origin` values (required when `WORKER_PRODUCTION=true` unless `REALTIME_ALLOW_ANY_ORIGIN=true`) |
| `REALTIME_TRUSTED_PROXIES` | Optional comma-separated proxy IP literals or CIDRs trusted for `X-Forwarded-For` |

Set `WORKER_EXECUTOR_URL` on the game gateway to advertise worker support. The gateway checks preview readiness through the runtime's read-only `GET /v1/build-readiness`, which loads modules from a CID-pinned public build. A published game's authority scope uses the catalog owner and game ID even when the Wasm blob is stored in a linked repository.

## Upgrading from direct PDS writes

Start the [standalone authority service](../../docs/content/_self-hosting/self-hosting.md#game-authority-and-moderation-services) before upgrading workers that host published Wasm worlds. The worker receives the game's DID and PDS origin for public reads. Only the authority service logs into that account and commits checkpoints and game records.

On the **worker**, remove `WORKER_AUTHORITY_NODE` and `WORKER_INTERNAL_TOKEN`. Either legacy setting with a nonempty value stops startup. Supply the authority and moderation URL/token pairs above, using a different secret for each service. Keep the receiving services' token lists in place. Each configured service requires both its URL and its token.

After restarting, load a saved world, trigger a checkpoint and reopen the world after it leaves memory. A healthy process alone cannot confirm that saves work. See the [upgrade procedure](../../docs/content/_self-hosting/self-hosting.md#upgrade-worker-connections) for token mapping and database migration.

## Build & test

From the repository root, build the Rust Wasmtime host and run the Rust and Dart test suites:

```sh
cargo build --locked --manifest-path apps/multiplayer_runtime/wasm_host/Cargo.toml
cargo test --locked --manifest-path apps/multiplayer_runtime/wasm_host/Cargo.toml
(cd apps/appview && dart pub get)
cd apps/multiplayer_runtime
dart pub get
WORKER_WASM_HOST="$PWD/wasm_host/target/debug/devolve-wasm-host" dart test
```

## Operator CLI (`worker-tool`)

`worker-tool` (compiled into the container image from `bin/worker_tool.dart`) provides local maintenance and offline Wasm verification:

- `worker-tool validate [--deterministic] path/to/module.wasm` — validates a Wasm module against the default `standard` requirements or the float-free `deterministic` requirements.
- `worker-tool preview [--deterministic] [--actor DID] [--input JSON] path/to/module.wasm OPERATION` — runs a single Wasm invocation locally and prints the JSON result.
