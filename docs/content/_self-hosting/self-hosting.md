---
title: Self-host Devolve
description: Run your own Devolve server, game gateway, multiplayer runtime, and AT Protocol PDS via Docker and environment variables.
---

Use this guide if you are operating your own Devolve services. Every containerized service lives under `apps/<service>/Dockerfile`. AppView accepts a mounted configuration file and separate secret files, or inline environment variables.

Instance operators handle licensing for content published through their instance and must offer source to remote users of modified AGPL servers as described in section 13. [Licensing for operators](/docs/licensing/)

## Services you can run

| Service | Container | Role |
| --- | --- | --- |
| **AppView** | `apps/appview/Dockerfile` (port `8787`, volume `/var/lib/rooms`) | Read-only firehose index (`/v1/games`, `/v1/sessions`, `/v1/activity`), ATProto OAuth (`/auth/*`), guest identity (`/ident/*`), and games hub (`/hub/`). |
| **Authority** | AppView Dockerfile, build target or command `authority` | Provisions per-game accounts, stores private checkpoints in `authority.db`, and writes custom game records to the authority PDS. |
| **Moderation reader** | AppView Dockerfile, build target or command `moderation` | Serves the operator’s blocklist and approved `did:web` publishers independently of the directory. |
| **Game CDN** | `apps/game_cdn/Dockerfile` (port `8081`) | Read-only edge/origin server that serves CID-verified files directly from build repositories. |
| **Multiplayer Runtime** | `apps/multiplayer_runtime/Dockerfile` (ports `8080` & `8081`) | Validates Wasm on `8080` and hosts multiplayer worlds (Relay, in-process 20 Hz `ReactPhysics3D`, and Wasm) and Agent Design Mode on `8081`. See [World Runtime](/docs/world-runtime/). |
| **PDS** | `ghcr.io/bluesky-social/pds:latest` (port `3000`, volume `/pds`) | Standard upstream AT Protocol PDS for guest accounts and published game repos. |

All Dockerfiles are built from the repository root (e.g. `docker build -f apps/appview/Dockerfile .`).

## How it fits together

In this example, a studio runs the directory, game CDN and Multiplayer Runtime.
Players connect directly to the runtime for live games.

```text
Publisher ──► Publisher portal or CLI ──► Publisher and build PDS

Browser ─┬──► Game CDN ─────────────────► Build PDS
         ├──► AppView ──────────────────► Sign-in, directory and tickets
         └──► Multiplayer Runtime ─┬────► World definition and Wasm module
                                   └────► Authority service ──► Game authority PDS
```

Replace these addresses with domains you control.

| Example address | Destination |
| --- | --- |
| `https://publish.example.com/publish/` | Publisher portal |
| `https://games.example.com` | Game CDN |
| `https://node.example.com` | AppView |
| `https://runtime.example.com` | Worker Runtime validation on port 8080 |
| `wss://worlds.example.com` | Worker Runtime WebSockets on port 8081 |

Route `/play/`, `/relay/`, `/physics/`, and `/wasm/` on the managed World WebSocket
origin to the runtime. If the studio runs its own game server, it can
advertise `wss://multiplayer.example.com/play/<hostDid>/<rkey>` instead.
AppView can index either [World definition](/docs/creating-worlds/#whats-in-a-world-definition).
See [Realtime Multiplayer](/docs/multiplayer/#where-multiplayer-runs) for the hosting options.
For [live player-agent MCP pairings](/docs/player-agents/#how-it-works), route
WebSocket upgrades on `/agent/backhaul/<id>` and HTTP requests on
`/agent/mcp/<id>` to the runtime on port 8081.

### Build storage

Game publishers upload blobs to their own PDS or linked storage. To support files over 50 MiB, configure `PDS_BLOB_UPLOAD_LIMIT` on the build PDS. See the [SDK build limits](/docs/publisher-cli/#release-storage--verification). AppView provisions linked storage on its configured `ident.pdsUrl` with OAuth and the same encrypted credential custody used for guest accounts.

### Game CDN origins

Set `GAME_ORIGIN` and `PUBLISHER_ORIGIN` to separate HTTPS origins. Set `APPVIEW_ORIGIN` to the public HTTPS origin that serves `/v1/moderation`. Use port 443 for AppView on Node. Supply each origin without a path, credentials, query or fragment. Set `GAME_ORIGIN` on AppView too if publishers will use its API origin with `devolve set-host`. AppView reads the service capabilities from that Game CDN.

Check these settings before upgrading. If `APPVIEW_ORIGIN` is missing or invalid, the Node gateway refuses to start and the edge gateway returns HTTP 503 for game requests. When AppView is unavailable, the gateway refuses to serve releases until it can check DID and game blocks again.

Agent authorization requires a configured publisher. The gateway sends the authorization response to that publisher and shows a local, non-cacheable receipt. Exclude query strings for `/api/agent-auth/callback` from proxy access logs.

### Game CDN temporary storage

The Node gateway keeps manifests and files up to 1 MiB in a shared 16 MiB memory cache. Larger PDS files use the system temporary directory. Give each process up to 1 GiB of writable, disk-backed temporary space. Set `TMPDIR` if the default directory is read-only or backed by RAM. The gateway verifies the size and SHA-256 CID before serving any bytes. It keeps up to 64 temporary files, evicts the least recently used idle files and releases the storage on exit.

Each gateway process handles up to 64 active requests, with four simultaneous PDS blob downloads and 32 more queued. Requests for the same blob share one download and read the verified result independently. When capacity is exhausted, the gateway returns HTTP 503 with `Cache-Control: no-store`.

The edge gateway uses a streaming Cache API for PDS files over 1 MiB. It uses `caches.default` unless the host provides `GAME_BLOB_CACHE`. Reserve `/.devolve-cache/` for gateway writes and allow objects up to the largest file you serve (256 MiB maximum). The gateway verifies each file before sending any bytes. If it cannot store and reopen a large file, it returns HTTP 503 with `Cache-Control: no-store`.

## Server environment variables (`apps/appview`)

| Variable | Required | Meaning |
| --- | --- | --- |
| `NODE_CONFIG_FILE` or `NODE_CONFIG_JSON` | Yes | Path to a mounted JSON file, or the inline JSON object. Both use the schema below. |
| `NODE_SECRET_FILE` | When `nodeSecret` is omitted | Node signing secret. Use the same value when migrating. |
| `PDS_ADMIN_PASSWORD_FILE` | When supplying the PDS admin password externally | Supplies `ident.serviceKey`. Configure `ident.pdsUrl` in the settings file. |
| `NODE_API_KEYS_FILE` | Optional | JSON object containing the existing `apiKeys` name-to-key mapping. |
| `OAUTH_CLIENT_JWKS_FILE` or `OAUTH_CLIENT_JWKS_JSON` | When `atproto` auth is enabled | Path to the private EC P-256 JWK or its inline JSON contents. |
| `DEVOLVE_CREDENTIALS_KEY_FILE` or `DEVOLVE_CREDENTIALS_KEY` | When `ident` is enabled | Base64-encoded 32-byte key used to encrypt guest PDS credentials in SQLite. Preserve this key when migrating. |

AppView also accepts a `_FILE` suffix for `PLAY_TICKET_SECRET`, `WORKER_SESSION_KEY`, `WORKER_INTERNAL_TOKEN`, `WORKER_INTERNAL_TOKENS`, and `CHALLENGE_SECRET_KEY`. Each file contains the same text the corresponding setting accepts inline. AppView removes one trailing newline from a file. Choose one source per setting. Specifying both sources, or mounting an unreadable or empty file, stops startup.

### Docker Compose example

This example assumes an AppView image built locally as `devolve-appview`. The settings file can live in your deployment repository. Keep secret files outside that repository and grant the container user (UID 10001) read access to the mounted files.

```yaml
services:
  appview:
    image: devolve-appview
    ports:
      - "127.0.0.1:8787:8787"
    environment:
      NODE_CONFIG_FILE: /etc/devolve/appview.json
      NODE_SECRET_FILE: /run/secrets/node_secret
      OAUTH_CLIENT_JWKS_FILE: /run/secrets/oauth_jwk
    configs:
      - source: appview_settings
        target: /etc/devolve/appview.json
    secrets:
      - node_secret
      - oauth_jwk
    volumes:
      - appview_data:/var/lib/rooms

configs:
  appview_settings:
    file: ./appview.json
secrets:
  node_secret:
    file: ${APPVIEW_SECRETS_DIR}/node-secret
  oauth_jwk:
    file: ${APPVIEW_SECRETS_DIR}/appview-oauth-private.jwk
volumes:
  appview_data:
```

Set `APPVIEW_SECRETS_DIR` on the Compose host to the directory containing your secrets. For a new installation, generate `node-secret` there with `openssl rand -hex 32` and generate the OAuth JWK as described below. For `appview.json`, use the OAuth example below with your public URL, allowed browser origins, and operator DID. To migrate an existing deployment, move the existing secret values into the files, remove their inline fields or variables, and recreate the container. AppView reads configuration at startup.

### AppView configuration schema

| Field | Type | Default / rule | Meaning |
| --- | --- | --- | --- |
| `publicBaseUrl` | string | — | Public HTTPS origin (`https://node.example.com`) for AppView OAuth and service URLs |
| `nodeSecret` | string | 32+ characters for HTTPS, 16+ for local HTTP | Node signing secret. Supply it here or via `NODE_SECRET_FILE`. |
| `apiKeys` | object | optional | Named API keys. Supply the mapping here or via `NODE_API_KEYS_FILE`. Operator login uses `adminDids`. |
| `dataDir` | string | required | AppView data directory for `identity.db`, `directory.db` and the default `policy.db` |
| `listen.port` | int | `8787` | Plain HTTP listen port (terminate TLS at your reverse proxy) |
| `listen.address` | string | `0.0.0.0` | Bind address |
| `allowedOrigins` | string[] | — | Browser origin allowlist for AppView HTTP endpoints that enforce CORS |
| `trustedProxies` | string[] | `[]` | Explicit proxy addresses trusted for `X-Forwarded-For` |
| `limits.connectionsPerIpPerMinute` | int | `60` | Per-IP throttle for AppView HTTP requests |
| `joinTokenTtlSeconds` | int | `900` (60–86400) | Issued join-token lifetime |
| `physics` | bool | `true` | Allows the physics template when an embedded server supplies a backend |
| `auth` | object | `["guest"]` | Sign-in providers — see [Authenticating](/docs/accounts/) and [Identity](/docs/identity/) |
| `adminDids` | string[] | `[]` | Account DIDs authorized to use the AppView operator API. An empty list disables operator access. |
| `ident` | object | off | [Hosted guest accounts](#hosting-guest-accounts) and optional account linking |
| `hub` | object | off | [Games directory & firehose consumer](#directory-indexing-and-cache-invalidation) (`{}` defaults to `ident.pdsUrl`) |

Config is fail-fast: invalid JSON, unknown keys, or out-of-range values abort startup without echoing secrets to logs.

### Directory indexing and cache invalidation

Enable the `hub` block in AppView's settings JSON to index game listings, public Worlds and activity records:

```json
{
  "hub": {
    "firehoseUrl": "wss://pds.example.com/xrpc/com.atproto.sync.subscribeRepos",
    "jetstreamUrl": "wss://jetstream2.us-east.bsky.network/subscribe",
    "docsUrl": "https://docs.example.com/docs/game-publishing/",
    "announcer": {
      "pdsUrl": "https://pds.example.com",
      "identifier": "official.example.com",
      "siteUrl": "https://games.example.com",
      "graceSeconds": 60
    }
  }
}
```

- `firehoseUrl` defaults to the `ident` block's PDS `subscribeRepos` endpoint when omitted.
- `jetstreamUrl` *(optional)* subscribes to an AT Protocol Jetstream feed filtered to `gg.devolve.game.catalog`, `gg.devolve.world`, and `gg.devolve.game.activity` so listings published on external PDSes (such as Bluesky accounts) enter the directory automatically.
- `announcer` *(optional)* posts one `app.bsky.feed.post` announcement after a new listing survives `graceSeconds` (supply the App Password via `ANNOUNCER_APP_PASSWORD` or `ANNOUNCER_APP_PASSWORD_FILE`).

For a compact directory, request `GET /v1/games?view=cards` with the same
`tag`, `cursor` and `limit` options as the full listing. Cards include the
game URI, DID, artwork URL when available and the display fields in `record`.
Use `If-None-Match` with the returned ETag to revalidate cards or game details.
Keep live counts separate by passing one URL-encoded `game` parameter per
visible catalog URI to `GET /v1/games/playing` (up to 50). The `counts` map
omits hidden and unlisted games. The full list API remains available.

To enable event-driven CDN cache invalidation, set `HUB_CACHE_PURGE_URL` and `HUB_CACHE_PURGE_TOKEN` (or `HUB_CACHE_PURGE_TOKEN_FILE`) on AppView. Lookups at `/v1/games/resolve?handle=<handle>&slug=<slug>` return opaque `cacheTags`; after a catalog, identity or moderation update, AppView POSTs `{"tags":[...]}` to your purge endpoint (retrying from SQLite until acknowledged with HTTP 204 or `{"success":true}`).

## Hosting guest accounts

Players who sign in with existing AT Protocol accounts keep their repositories on their current PDS. To offer instant-play guest accounts, point AppView at a PDS you administer. AppView uses its admin access to create guest accounts there. You operate that PDS’s storage, backups, and account administration. [Credential custody](/docs/identity/)

```json
{
  "ident": {
    "pdsUrl": "https://pds.example.com",
    "handleDomain": "players.example.com",
    "linkBlueskyGuests": true
  }
}
```

Supply the PDS admin password with `PDS_ADMIN_PASSWORD_FILE` and configure the credential encryption key described above. `handleDomain` is the suffix for generated guest handles. Enable `linkBlueskyGuests` to let players link a guest DID to an existing OAuth account. This option defaults to false.

## Enable AppView OAuth

Use the AppView’s public HTTPS origin as `publicBaseUrl` and as the `node` in your operator CLI context. The examples below use `https://appview.example.com`. If player sign-in already works on this AppView, reuse its OAuth key and provider settings and go straight to the operator allowlist.

**1. Set the AppView signing key.** For a new OAuth installation, run the following from the repository root on a trusted machine.

```sh
cd apps/appview
umask 077
dart pub get
dart run tool/gen_client_jwks.dart "$HOME/.config/devolve/appview-oauth-private.jwk"
```

The generator writes a private JWK to that file. Mount the generated file as the OAuth secret and set `OAUTH_CLIENT_JWKS_FILE` to its path inside the container. With inline configuration, set `OAUTH_CLIENT_JWKS_JSON` to the file’s JSON contents. Keep the file outside the repository and reuse the secret across restarts.

**2. Enable the provider and authorize your DID.** For a new file-based deployment, save the following as `appview.json` and provide `NODE_SECRET_FILE`. For an existing deployment, merge the OAuth and allowlist fields into its configuration. Replace the example origins and DID. To find your DID, query your entryway’s handle resolver, for example `curl -fsS 'https://bsky.social/xrpc/com.atproto.identity.resolveHandle?handle=your.handle.example'`. Copy the returned `did` value.

```json
{
  "publicBaseUrl": "https://appview.example.com",
  "allowedOrigins": ["https://games.example.com"],
  "dataDir": "/var/lib/rooms",
  "auth": {
    "providers": ["guest", "atproto"],
    "atproto": {
      "clientName": "Example AppView",
      "entrywayUrl": "https://bsky.social",
      "plcDirectoryUrl": "https://plc.directory"
    }
  },
  "adminDids": ["did:plc:abcdefghijklmnopqrstuvwx"]
}
```

AppView reads these settings at startup. Restart it with the updated environment. For a single-operator installation, list only your account DID. Players can sign in without an entry in `adminDids`.

**3. Verify the deployment.** Run these requests against the public origin. Both should return HTTP 200 with JSON. The client metadata should advertise `https://appview.example.com/auth/callback` under `redirect_uris`. The JWKS should contain a public P-256 key.

```sh
curl -fsS https://appview.example.com/oauth/client.json
curl -fsS https://appview.example.com/oauth/jwks.json
```

With the updated operator CLI, select a context whose `node` matches that origin. Open the sign-in URL on the machine running the CLI, then verify operator access with a read-only request.

```sh
devolve-operator login your.handle.example --context studio
devolve-operator moderation list --context studio
```

To enable a browser operator console, set AppView's `OPERATOR_WEB_ORIGIN`
to the console's HTTPS origin. AppView returns browser operator sign-ins
to `/oauth/callback` on that origin. The console and CLI both use the same
`adminDids` list and one-hour operator sessions.

## Game authority and moderation services

The Worker Runtime runs each world's game logic. A separate process, `node authority`, manages one PDS account per game and keeps its encrypted credentials in `authority.db`. See [World checkpoints](/docs/updating-world-state/#where-state-lives) for how each game uses its repository.

Workers can run on different hosts from AppView and the authority service. When loading a published Wasm world, the worker validates the module and asks the authority service for the game's DID and PDS origin. The service verifies the catalog listing before creating a new account. The worker reads and writes private checkpoints through the authority service, which stores them in `authority.db`. The authority service sends custom game records to the game authority PDS. PDS sessions stay in that service. A worker token still permits record requests across games served by that authority. Treat it as a trusted service credential.

| Process | Storage and configuration |
| --- | --- |
| `node` (AppView) | `dataDir/identity.db` holds guest and publisher links and encrypted credentials. `dataDir/directory.db` holds the index, firehose cursor and feed curation. The operator API edits `MODERATION_DB` (default `dataDir/policy.db`). |
| `node moderation` | Set `MODERATION_DB` to the same SQLite file AppView updates and mount its directory read-only. Set `WORKER_INTERNAL_TOKENS` to a comma-separated list of `name:secret` pairs for the authority service and workers. Each secret must be at least 32 characters. |
| `node authority` | Mount a dedicated writable volume at `AUTHORITY_DATA_DIR` for `authority.db`. Set `AUTHORITY_PDS_URL`, `AUTHORITY_HANDLE_DOMAIN`, `PDS_ADMIN_PASSWORD`, a separate 32-byte base64 `AUTHORITY_CREDENTIALS_KEY`, `AUTHORITY_MODERATION_URL`, `AUTHORITY_MODERATION_TOKEN`, and `WORKER_INTERNAL_TOKENS` for workers. Use one active authority process per volume. |
| Worker runtime | Set `WORKER_AUTHORITY_URL` and `WORKER_AUTHORITY_TOKEN` to the authority origin and its worker secret. Set `WORKER_MODERATION_URL` and `WORKER_MODERATION_TOKEN` to the moderation origin and its read secret. Set the same `PLAY_TICKET_SECRET` on AppView and Worker Runtime so the runtime can verify AppView's tickets. |

To enable publisher secret management, set `PUBLISHER_AUTHORITY_URL` on the AppView to the authority HTTPS origin (loopback HTTP also works). Give both processes a separate shared `PUBLISHER_AUTHORITY_TOKEN` of at least 32 characters, or use its `_FILE` variant. AppView uses the same connection to discover provisioned game authority DIDs for public game details. The authority stores sealed API keys and approved grant hashes in `$AUTHORITY_DATA_DIR/authority.db`. It derives a per-game encryption key from `AUTHORITY_CREDENTIALS_KEY` with HKDF-SHA256 and seals each value and its approvals with AES-256-GCM. Back up that key separately from the database.

On the **authority service**, set `WORKER_HTTP_SCOPES` or `WORKER_HTTP_SCOPES_FILE` to a JSON object mapping worker names from `WORKER_INTERNAL_TOKENS` to exact game scopes. For example, this assignment permits only the worker named `east` to call approved endpoints for one game.

```json
{"east":["g/did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/3k2a222222222"]}
```

HTTP access is denied by default, including for public endpoints. Use a unique token per worker and a separate moderation token. Wildcards and unknown worker names fail startup. Restart the authority after changing assignments. This setting applies to outbound HTTP. Existing authority record and moderation permissions are unchanged. Grant hashes are public identifiers, so a stolen worker credential can invoke live grants in its assigned games.

Keep internal routes private and disable logging of authorization headers and request bodies. The AppView handles plaintext during provisioning. Its publisher token authorizes secret management across games. Isolate worker processes from the authority's files, credentials and administrative network.

Production workers require Linux x86-64 or ARM64 with `close_range` and seccomp filter support. The Wasmtime child closes extra descriptors, disables core dumps and installs a syscall allowlist before reading any module. It cannot create sockets, open files or spawn processes. The parent verifies the sandbox profile at production startup and when launching each child. Keep the runtime binary and host binary together when updating. Use the unprivileged container user and configure container CPU and memory limits.

Each HTTP-enabled room has a dedicated single-instance process that exits when the room closes. `WORKER_MAX_HTTP_WORLDS` limits these processes to 16 by default, within the total Wasm instance budget. Set it to zero to disable these rooms. Local previews without HTTP can run on other platforms. Production mode rejects inline modules and the private-network development override.

For each worker HTTP attempt within quota, the authority checks moderation, resolves the publisher's current listing and verifies the pinned release before contacting the approved public HTTPS endpoint. These dependencies must be reachable or the call fails. Restrict outbound network access to keep internal services and metadata endpoints unreachable from the public request path. See [the worker ABI](/docs/worker-abi/) for approval, revocation and provider trust requirements.

The authority and moderation commands use the same image as AppView. Both default to loopback port 8787. For containers, set `AUTHORITY_ADDRESS` and `MODERATION_ADDRESS` to `0.0.0.0` in their respective containers and publish their internal routes behind HTTPS. To change ports, set `AUTHORITY_PORT` or `MODERATION_PORT` and update the container health check. Authority secrets accept the `_FILE` form. Configure the PDS to accept newly provisioned handles in `AUTHORITY_HANDLE_DOMAIN`. Both services expose `GET /health`. If identity and game authorities use the same PDS, its admin password can reset accounts in both groups. To isolate PDS administrator access as well, configure a separate authority PDS with its own admin credential.

To keep joins available through directory downtime, point the authority and worker at the independent moderation reader. AppView and that reader need access to the same local policy volume. The worker and authority communicate with it over HTTP. A smaller installation can point both moderation URLs at AppView and configure `WORKER_INTERNAL_TOKENS` there. In that configuration AppView availability matters for policy. Ticket issuance also needs a running identity endpoint when a player needs a fresh ticket.

### Upgrade worker connections

1. Check the database layout before starting the new services. If you still have a combined `rooms.db`, follow [the offline migration](#migrate-an-existing-roomsdb) below. If the stores are already separate, keep the existing volumes and keys.
2. Start AppView and the moderation reader if used. On the process serving moderation, register two different secrets in `WORKER_INTERNAL_TOKENS`, for example `runtime:<read-secret>,authority:<policy-secret>`. Set `AUTHORITY_MODERATION_TOKEN` on the authority to the value of `<policy-secret>`. Set `WORKER_MODERATION_TOKEN` on the worker to the value of `<read-secret>`. Use the same moderation origin for both clients.
3. Start the authority with its own `WORKER_INTERNAL_TOKENS`, for example `runtime:<write-secret>`. Set `WORKER_AUTHORITY_TOKEN` on the worker to the value of `<write-secret>`. Use independent random secrets of at least 32 characters. Clients send only the secret, without the name or angle brackets.
4. On the **worker only**, remove `WORKER_AUTHORITY_NODE` and `WORKER_INTERNAL_TOKEN`. Nonempty legacy values stop startup. Set `WORKER_AUTHORITY_URL` to the standalone authority origin and `WORKER_MODERATION_URL` to the moderation origin. In production use HTTPS origins without paths, credentials, queries or fragments. Each configured URL requires its matching token and vice versa. A worker without an authority connection cannot open published Wasm worlds.
5. Restart the worker and rejoin a saved world. Confirm it loads the previous checkpoint, then trigger a save and verify it survives unloading and reopening the world. Check worker logs for failed writes. A successful `/health` response only checks the running process.

Build from the repository root with `docker build --target authority -f apps/appview/Dockerfile .` to start the authority by default. The `moderation` target selects the independent reader. Omitting the target builds AppView. You can also pass `authority` or `moderation` as an argument to the default image.

### Pause or audit worker HTTP

Give AppView and the authority a dedicated shared `OPERATOR_AUTHORITY_TOKEN` of at least 32 characters, or use `OPERATOR_AUTHORITY_TOKEN_FILE`. Configure `OPERATOR_AUTHORITY_URL` on AppView with the authority HTTPS origin. It defaults to `PUBLISHER_AUTHORITY_URL` when already configured. Keep the internal route private. The operator CLI uses the existing AppView operator session and never needs the service token. Without the token the operator controls are unavailable.

Use a signed-in operator context and the full game catalog URI. Replace the example URI and context with yours.

```sh
game='at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/3k2a222222222'
devolve-operator http pause --game "$game" --reason cost --context studio
devolve-operator http status --game "$game" --context studio
devolve-operator http audit --game "$game" --limit 50 --context studio --json
```

Use `--global` in place of `--game "$game"` for the whole authority. Pause reasons are `abuse`, `cost`, `incident` or `maintenance`. A pause stops new public and credentialed provider calls from open and future rooms. The authority tries to cancel outstanding requests and discards late replies. A provider may already have processed or charged a request. Games receive `request_failed`. WebSockets, authority record writes and secret management stay available.

To clear a game pause, run `devolve-operator http resume --game "$game" --revision N --context studio`, replacing `N` with the latest `game.revision`. For a global resume use `--global` and `global.revision`. A stale revision is rejected. Check `effectivePaused` afterwards because both switches apply. Neither a restart nor a global resume clears a game pause.

Audit pages include provider hostname, grant hash, module CID, worker name, status, timing and outcome. Authorization failures are aggregated by minute. Game history includes global changes. Use `--before` with `nextBefore` to fetch older entries. Timestamps are UTC epoch milliseconds. The authority prunes request history in batches after seven days or roughly one million events. Control changes are kept for 90 days. No headers, URL paths, query strings or payloads are recorded.

If a command times out, confirm the state before assuming a pause took effect. If the authority is unreachable, block provider egress at the network layer. If `storageHalted` is true, repair authority storage and verify the saved pauses before restoring egress after restart. A failed pause write only stops dispatch in memory.

### Migrate an existing rooms.db

1. Stop workers and AppView, and take an offline backup of the old data directory and its credential key. Keep the old PDS and handle domain configured for existing accounts.
2. Set `DEVOLVE_CREDENTIALS_KEY_FILE` to the existing key file and `AUTHORITY_CREDENTIALS_KEY_FILE` to a new key file generated with `openssl rand -base64 32`. Run the new image’s `node split-store /old/rooms.db /new/cutover` command (Docker entrypoint arguments are `split-store /old/rooms.db /new/cutover`). The output directory must be new. The command copies a consistent SQLite snapshot, re-encrypts game credentials, and preserves existing DIDs, publisher links, policy, and firehose cursors. It leaves the source available for rollback.
3. Point AppView’s `dataDir` at `cutover/appview` and its `MODERATION_DB` at `cutover/policy/policy.db`. Mount only `cutover/policy` for the moderation reader and only `cutover/authority` for the authority service. Give the service users access to their respective paths. Keep the existing identity key with AppView and the new authority key with the authority service.
4. Start AppView, moderation, and authority. Configure the worker’s two service URLs and tokens, then start workers. Join a previously saved world and verify its checkpoint. Before accepting new writes, you can roll back by restoring the previous binaries, settings, and original database. After new writes, reconcile new bindings and rotated credentials before rolling back.

### Multiplayer Runtime environment variables (`apps/multiplayer_runtime`)

| Variable | Default | Meaning |
| --- | --- | --- |
| `WORKER_AUTHORITY_URL` / `WORKER_AUTHORITY_TOKEN` | — | Authority service for provisioning and writing hosted game records and checkpoints |
| `WORKER_AUTHORITY_PDS` | `https://pds.devolve.gg` | Fallback PDS for public reads |
| `REALTIME_ALLOWED_ORIGINS` | `""` (all) | Comma-separated origin allowlist enforced on World and Agent backhaul WebSocket upgrades. Include the literal `null` to allow hosted games in sandboxed iframes. |
| `REALTIME_TRUSTED_PROXIES` | `""` | Comma-separated reverse-proxy IPs trusted for `X-Forwarded-For` |
| `WORKER_MODERATION_URL` / `WORKER_MODERATION_TOKEN` | — | Authenticated moderation snapshot for world admission |
| `REALTIME_MAX_SESSIONS` / `REALTIME_MAX_CAPACITY` | `256` / `4096` | Global concurrent session and capacity caps |
| `REALTIME_MAX_SESSIONS_PER_DID` / `REALTIME_MAX_SESSIONS_PER_GAME` | `3` / `4` | Per-host and per-game live World caps |
| `REALTIME_MAX_INBOUND_MSGS_PER_SEC` | `30` | Inbound messages per second per socket for Relay and Wasm. If explicitly set, also the Physics fallback. |
| `REALTIME_PHYSICS_MAX_INBOUND_MSGS_PER_SEC` | `120` when both variables are unset | Inbound messages per second per Physics socket. |
| `AGENT_RELAY_MAX_PAIRINGS` / `AGENT_RELAY_MAX_PAIRINGS_PER_IP` | `256` / `4` | Global and per-IP caps for [live player-agent MCP](/docs/player-agents/) pairings |
| `AGENT_RELAY_MAX_REQUEST_BYTES` | `4194304` (4 MiB) | Max MCP request and WebSocket frame size for Design Mode tool calls |

## Running with Docker / Coolify / Traefik

1. Build `apps/appview/Dockerfile` from the repository root (in Coolify, select the **Dockerfile** build pack with `Dockerfile Location: apps/appview/Dockerfile` and base directory `/`).
2. Expose port `8787` behind HTTPS (Traefik, Caddy, or Nginx). Route WebSocket upgrades to the Multiplayer Runtime separately.
3. Attach a persistent volume at `/var/lib/rooms` for AppView data.
4. Mount your settings and secrets as shown in the Compose example, or supply their inline values through the deployment environment.
5. With the directory enabled, `curl -fsS https://<DOMAIN>/v1/sessions` returns the indexed public worlds.

To run the AppView image directly with inline settings, set the variables below and run these commands from the repository root.

```sh
docker build -f apps/appview/Dockerfile -t devolve-appview .
docker run -p 8787:8787 -v rooms-data:/var/lib/rooms \
  -e NODE_CONFIG_JSON="$NODE_CONFIG_JSON" \
  -e OAUTH_CLIENT_JWKS_JSON="$OAUTH_CLIENT_JWKS_JSON" \
  -e DEVOLVE_CREDENTIALS_KEY="$DEVOLVE_CREDENTIALS_KEY" \
  -e PLAY_TICKET_SECRET="$PLAY_TICKET_SECRET" \
  devolve-appview
```

Back up each SQLite database using SQLite’s backup API or an offline snapshot. Keep the matching credential keys and configuration in your secret backup. Live session state is RAM-only by design.

## Running locally without Docker

```sh
cd apps/appview
NODE_CONFIG_JSON='{"publicBaseUrl":"http://127.0.0.1:8787","nodeSecret":"dev-secret-at-least-16-chars","apiKeys":{"default":"dev-api-key"},"dataDir":"/tmp/devolve-data"}' \
  dart run bin/node.dart
```

The server handles `SIGINT`/`SIGTERM` by draining active connections cleanly (peers receive close code `1001`). See [Games hub & catalog](/docs/games-hub/#appview-directory-endpoints) for the public directory endpoints.
