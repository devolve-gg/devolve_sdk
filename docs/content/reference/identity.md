---
title: Identity & credential custody
description: Which credentials the player, AppView, PDS, and Multiplayer Runtime hold, and what each one can do.
---

## Who holds each credential

| Credential | Holder and purpose |
| --- | --- |
| **Guest recovery key** | The player's device keeps the ES256 private key. AppView stores the public key and checks a signed, single-use challenge during recovery or account linking. This proves control of the Devolve guest account to AppView, though the PDS operator still administers the underlying account. |
| **AppView OAuth client signing key** | AppView uses this private key to prove its identity to the player's authorization server. Its public keys are published at `/oauth/jwks.json`. |
| **Browser player OAuth grant** | The browser authorizes the game's public client, keeps its OAuth tokens and non-extractable DPoP key, and sends repository requests to the player's PDS. The Game CDN keeps these credentials in the player shell outside the sandboxed game frame. |
| **PDS service authorization JWT** | The player's PDS signs this short-lived proof for the AppView DID and player-session method. AppView accepts it once at `/ident/service-auth` and issues a `gs_…` session. |
| **AppView session (`gs_…`)** | The player receives this bearer token after guest setup, recovery, or AppView sign-in. It identifies the player to AppView. |
| **Guest PDS access token** | AppView gives the guest a PDS session backed by an AT Protocol app password. The game uses it to write records and upload blobs to that guest's repository. |
| **World play ticket (`pt_…`)** | AppView mints a short-lived ticket for one World. The Multiplayer Runtime checks its signature, destination, expiry, and single-use ID when the player connects. |
| **Game authority PDS credentials** | Only the authority service signs in to the game's PDS account. The Multiplayer Runtime forwards [checkpoint and record requests](/docs/worker-abi/#3-unified-atproto-authority-records) to that service. |

For SDK usage, see [Authenticating](/docs/accounts/) and [Player content](/docs/player-content/).

## Storage and recovery

The browser SDK encrypts its local keystore with AES-GCM. By default, it uses a non-extractable WebCrypto key stored in IndexedDB. If you call `openKeystore({ passphrase })`, it derives the encryption key from that passphrase and a per-record salt instead. If the encrypted keystore is cleared, the guest recovery key is lost.

AppView stores hosted guest PDS credentials encrypted in `identity.db`, with each guest's DID bound to the ciphertext. You provide the 32-byte encryption key via `DEVOLVE_CREDENTIALS_KEY_FILE` or `DEVOLVE_CREDENTIALS_KEY`, and you need that same key to restore a backup. When reissuing guest PDS access, AppView tries the stored app-password session first and can fall back to its PDS admin credentials if needed.

## Implementation

| Package or service | Responsibility |
| --- | --- |
| `devolve_core` | Device key generation, recovery proofs, guest account access, record migration, and play-ticket requests. |
| `atproto_oauth_client` and `devolve_oauth` | Identity resolution, OAuth discovery, client assertions, and AppView/native OAuth adapters. |
| AppView | Player sign-in, guest setup and recovery, DID linking, credential storage, and play-ticket issuance. |
| Multiplayer Runtime | Checks play tickets using the secret it shares with AppView. |
