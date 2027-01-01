# Devolve Operator CLI (`devolve-operator`)

Privileged administration CLI for operators running a Devolve installation. This package is intentionally separated from [`apps/publisher_cli`](../publisher_cli/README.md) (`devolve`) and is never bundled into public developer downloads.

## Build

```sh
cd apps/operator_cli
dart pub get
mkdir -p build
dart compile exe bin/devolve_operator.dart -o build/devolve-operator
./build/devolve-operator --help
```

## Configuration (`~/.config/devolve/operator.json`)

Every command requires an explicit `--context NAME` (there is no `defaultContext` fallback). On POSIX systems, the config file must be owner-only (`chmod 600 ~/.config/devolve/operator.json`). Set `DEVOLVE_OPERATOR_CONFIG_DIR` or pass `--config PATH` to use an alternate location.

```json
{
  "contexts": {
    "studio": {
      "gateway": "https://games.example.com",
      "publisher": "https://publish.example.com",
      "node": "https://devolve.example.com",
      "pds": "https://pds.example.com",
      "executor": "https://executor.private.example.com",
      "backups": {
        "node": {"path": "/backups/node.sqlite3"},
        "gateway": {"path": "/backups/gateway.sqlite3"},
        "pds": {"path": "/backups/pds.tar.zst"}
      }
    }
  }
}
```

### Operator sign-in

Enable AT Protocol OAuth on AppView and put your account DID in the top-level `adminDids` list in its node configuration. To restrict administration to one account, list only your DID. Restart AppView to apply changes. An empty list disables operator access. [Configure and verify AppView OAuth](../../docs/content/_self-hosting/self-hosting.md#enable-appview-oauth)

```sh
devolve-operator login your.handle.example --context studio
devolve-operator moderation list --context studio
devolve-operator logout --context studio
```

Open the sign-in URL on the machine running the CLI. AppView verifies your identity with the `atproto` scope, checks the allowlist, and issues a one-hour operator session. The CLI encrypts the session under `operator-sessions/` and binds it to the context name and node origin. It migrates a legacy token on first use. The operator tool has its own OS key, separate from publisher sessions. For Linux prerequisites and the optional headless key file, see [Session storage](../publisher_cli/README.md#session-storage). Use a dedicated key file for operator credentials. Logout revokes the session on AppView. Restarting AppView invalidates all operator sessions.

When upgrading, configure `adminDids` and deploy the updated AppView and CLI together. Previous CLI versions that send `DEVOLVE_OPERATOR_TOKEN` will receive HTTP 401. Remove the obsolete token and `operatorTokenEnv` setting after upgrading. Health, game inspection and backup checks can run without login.

## Worker HTTP incident controls

Use `http pause`, `http status`, `http resume` and `http audit` with either `--global` or `--game` and the full catalog URI. These commands affect outbound game API calls. See [setup, examples and recovery](../../docs/content/_self-hosting/self-hosting.md#pause-or-audit-worker-http) for the required authority token and revision checks.

## Commands

```sh
# Health, release inspection, and read-only SQLite backup checks
devolve-operator health --context studio
devolve-operator game inspect https://games.example.com/g/PUBLISHER/GAME_ID/ --context studio
devolve-operator backup status --context studio

# Moderation and did:web approvals on AppView
devolve-operator moderation list --context studio
devolve-operator moderation block did:plc:... --kind did --note "abuse" --context studio
devolve-operator moderation unblock did:plc:... --kind did --context studio
devolve-operator did-web list --context studio
devolve-operator did-web allow did:web:studio.example.com --context studio
devolve-operator did-web revoke did:web:studio.example.com --context studio

```

Use `--json` for machine-readable output. Exit status `1` means the command failed and `2` means a read-only diagnostic (`health` or `backup status`) reported an unhealthy or incomplete state.
