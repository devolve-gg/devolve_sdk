# Worker HTTP incident controls and rollout

**Implemented in the SDK.** See the [operator instructions](content/self-hosting.md#pause-or-audit-worker-http). Staging and deployment checks remain installation-specific. An operator should be able to stop outbound worker HTTP for one game or the entire installation, verify that the stop took effect, and investigate recent calls without seeing API keys or player data.

Keep enforcement in the authority service. It already resolves grants, opens credentials and sends the provider request. Its existing moderation snapshot can be cached for five seconds, which is too long for an emergency stop. Use the existing single active authority process and its `authority.db`. No new service, Wasm ABI change or publisher login flow is needed.

## 1. Stop and resume calls

Use these subcommands in `devolve-operator` using its existing installation selection and operator sign-in. Require exactly one target. A game target is the developer's full catalog URI, `at://<publisher-did>/gg.devolve.game.catalog/<tid>`. The authority validates it and derives `g/<publisher-did>/<tid>`. Never infer a publisher from a game ID or storage DID.

| Subcommand | Result |
| --- | --- |
| `http pause --game <uri> --reason abuse` | Stop public and credentialed calls for this game, including calls from open rooms. |
| `http pause --global --reason incident` | Stop worker HTTP for every game. Keep individual game pauses intact. |
| `http status --game <uri>` | Show the global and game states, effective decision, revisions, last changes and outstanding call count. |
| `http status --global` | Show the global state, revision and number of paused games. |
| `http resume --game <uri> --revision <n>` | Clear only the specified game pause. Refuse a stale revision. |
| `http resume --global --revision <n>` | Clear the global pause. Games paused individually stay paused. |
| `http audit --game <uri> --limit 50` | Return recent decisions and control changes. Support `--global`, pagination and `--json`. |

Use fixed reason codes such as `abuse`, `incident`, `cost` and `maintenance`. Return the committed state on repeated pauses. Resuming only removes a restriction. It cannot grant a worker access, restore a revoked key, override moderation or reset a quota. Keep joins, gameplay, checkpoints, secret rotation and removal available.

### Enforcement and timing

1. In `AuthorityStore`, persist the global state and per-game overrides with a monotonically increasing revision per target. Keep revisions after resume. Write the change and its operator audit event in one transaction.
2. In `WorkerInternalApi`, authenticate the worker and verify `WORKER_HTTP_SCOPES` first. Check both pause states before authority lookup, catalog reads or quota consumption. Capture both revisions. Deny on a state read failure.
3. In `WorkerHttpService.dispatch`, check both states and revisions again after asynchronous grant resolution, before opening the secret. Make the final decision, daily quota debit and audit reservation atomically. Register the request and start the transport without yielding between the final check and dispatch. Never hold a database transaction across network I/O.
4. On pause, cancel matching active transports where possible. Discard completions from older revisions, even after a rapid resume. Acknowledge success only after the pause is durable and active calls have been marked cancelled. No new dispatch may start after acknowledgement. A provider may have processed a request already sent. Do not retry it automatically.
5. Return the existing generic `request_failed` result to Wasm. Keep the specific cause in the operator audit. Preserve charges for calls already dispatched.

## 2. Keep a bounded audit trail

Record each provider attempt in `authority.db` before sending. Generate the ID at the authority. Finalize the row on completion. On restart mark unfinished entries `outcome_unknown` and never replay them.

| Event | Fields |
| --- | --- |
| Provider attempt | ID, UTC time, game scope, authenticated worker name, verified module CID, grant hash, method, provider hostname, credentialed flag, outcome, HTTP status if known and elapsed milliseconds |
| Denial | UTC minute, authenticated worker, assigned game if known, fixed reason code and count. Aggregate repeated denials to bound write volume. |
| Pause or resume | UTC time, authenticated operator DID, target, previous and new state, revision and reason code |

Derive destination metadata from the verified grant. Use the grant hash to distinguish paths on the same host. Exclude URL paths and queries, headers, bodies, keys, tokens, player identifiers, caller-supplied messages and raw exceptions from database rows, application logs and proxy logs. Use fixed outcome codes for timeout, provider failure, rejected response, cancellation and success. Apply the [OWASP logging guidance](https://cheatsheetseries.owasp.org/cheatsheets/Logging_Cheat_Sheet.html) to redaction and access tests.

Retention targets are seven days or one million request rows, whichever comes first, and 90 days for operator changes. Prune in small indexed batches. Keep control history separate from request eviction. Return at most 100 rows per page using a stable cursor. Report the earliest retained timestamp and alert on storage pressure.

If the authority cannot reserve an audit row, do not dispatch. If finalization fails, preserve the pending record, alert and suspend further dispatch until storage recovers. If a pause cannot be persisted, stop dispatch in memory and report the failure explicitly. Never report a durable pause on a failed write.

## 3. Protect the operator controls

Extend `OperatorSessions` to return the verified DID after checking expiry, revocation and current `adminDids` membership. Serve status, audit and state changes under `/operator/worker-http` in AppView. Derive the actor from the session and reject caller-supplied actor fields.

Forward only validated operations to a private authority route under `/internal/operator/worker-http`. Use a distinct `OPERATOR_AUTHORITY_TOKEN` with file support and the configured authority origin. Reject reuse of publisher, moderation or worker credentials. Disable redirects, bound payloads and return `Cache-Control: no-store`. Never expose these routes to Wasm or add the commands to the publisher CLI.

If the control path is unreachable, report state as unknown. The emergency fallback is to block provider egress at the network layer, then remove the affected `WORKER_HTTP_SCOPES` assignments and restart the authority. Verify the block before restoring connectivity.

## 4. Verify and roll out

| Test | Required result |
| --- | --- |
| Pause game A while A and B use identical Wasm bytes | Both kinds of HTTP stop for A. B continues. Players in A can still join and save. |
| Pause during catalog lookup, provider I/O and rapid pause/resume | Pending lookups never send. Old responses never reach Wasm. The provider receives no automatic retry. |
| Restart, stale resume, global pause over a game pause | State survives restart. Stale resume fails. Global resume preserves the game pause. |
| Unauthorized access | Worker, player, publisher, expired operator and removed administrator credentials cannot read audit events or change controls. |
| Synthetic keys and player data in headers, URLs, errors and bodies | Search audit rows, CLI output and service logs for the test values. None appear. |
| Database failures, crash recovery and denial floods | Missing audit capacity stops calls. Unknown outcomes remain visible. Retention and pagination stay bounded. |

Run the authority, AppView, operator CLI and worker integration suites first. Then exercise two staging games with a controlled HTTPS endpoint and verify the provider's request count independently of the audit log.

Before opening access to third-party publishers, complete these deployment checks outside the SDK repository.

- Restrict the authority's public request path to public HTTPS. Keep private services and metadata addresses unreachable from that path, including over IPv6. Verify the required moderation, DNS and PDS connections still work. Follow the [OWASP SSRF guidance](https://cheatsheetseries.owasp.org/cheatsheets/Server_Side_Request_Forgery_Prevention_Cheat_Sheet.html).
- Load-test CPU, memory and process limits at the chosen `WORKER_MAX_HTTP_WORLDS` setting. Verify rejection at capacity and process cleanup after room closure. Record the tested limits in the deployment repository. See [container resource constraints](https://docs.docker.com/engine/containers/resource_constraints/).
- Use a dedicated provider key with minimal permissions, a provider spending cap and a low Devolve daily limit. Verify one live call, rotation, revocation and both pauses. A request count cannot guarantee a monetary ceiling.

Roll out to one assigned game first. Verify the pause and resume procedure before adding more scopes. For rollback, block provider egress and clear HTTP assignments before reverting to a version that cannot read the pause state. Keep the audit data for investigation.
