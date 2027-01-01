# Devolve Publisher CLI

## Install a release

Install the latest signed release directly:

```sh
# macOS or Linux
curl -fsSL https://raw.githubusercontent.com/devolve-gg/devolve_sdk/master/install.sh | sh
```

```powershell
# Windows (PowerShell)
irm https://raw.githubusercontent.com/devolve-gg/devolve_sdk/master/install.ps1 | iex
```

The Unix installer requires OpenSSL 3 or newer. On macOS, install it with `brew install openssl@3` if necessary. The installer embeds the pinned Ed25519 root public key (`apps/publisher_cli/release/root.pub`), verifies `release-keys.json` and `downloads.json` signatures from `https://devolve.gg/agents/publish`, checks the archive SHA-256, and verifies `devolve --version` before installing into `~/.local/bin` (override with `--dir` or `DEVOLVE_BIN_DIR`).

For offline installs or pinning a known SHA-256 explicitly, pass `--source` and `--sha256` to the repository-root `install.sh` (or use `apps/publisher_cli/tool/install.sh` / `tool/install.ps1` with an independently trusted digest):

```sh
# macOS or Linux offline / pinned digest
sh install.sh --source /path/to/release --sha256 "$SHA256"
```

```powershell
# Windows offline / pinned digest
$env:DEVOLVE_INSTALL_SOURCE = 'C:\path\to\release'
$env:DEVOLVE_INSTALL_SHA256 = $Sha256
.\install.ps1
```

Both installers select AMD64 or ARM64 automatically and verify the executable target before moving it into `~/.local/bin` on Unix or `%LOCALAPPDATA%\Devolve\bin` on Windows. Add that directory to your `PATH` if needed. Set `DEVOLVE_BIN_DIR` to choose another writable absolute directory. Unix installation uses `curl`, `openssl` (or `--insecure-checksum-only`), `unzip`, and `sha256sum` or `shasum`.

## Build from source

The CLI uses Dart 3.12 or later and the system SQLite library. From the Devolve SDK checkout, build the executable and put it on your PATH.

```sh
cd apps/publisher_cli
dart pub get
mkdir -p build
dart compile exe bin/devolve.dart -o build/devolve
./build/devolve --help
```

You can also run `dart run bin/devolve.dart` from `apps/publisher_cli` during development. Both forms use the same config and local publishing state. The CLI and browser share [build validation and publishing in the Dart SDK](../../packages/devolve_publishing/lib/devolve_publishing.dart). For privileged server administration, use [`apps/operator_cli`](../operator_cli/README.md) (`devolve-operator`).

## Version and update checks

```sh
devolve --version
devolve version --json
devolve update --check --json
devolve update
```

`version` and `doctor` report the package version, Git revision, build target and Dart version. Direct builds without a revision define report `unknown`. The packaging tool embeds the checkout’s HEAD revision when Git is available.

Only the explicit `update` command contacts the selected publisher for updates. It sends no credentials and follows no redirects. Use `--check` to inspect availability without installing. The embedded Ed25519 root (`updateKey` in version output) verifies `release-keys.json` and its detached signature. Only an authorized release key may sign `downloads.json`. A verified check returns the authorization version as `keyVersion`. Changing publishers cannot change the root. Unpinned builds can check older manifests with `verified: false` and refuse installation.

`devolve update` installs only a higher semantic version for this platform. It verifies the ZIP checksum and checks the staged executable's version, revision, platform and embedded key. It replaces the executable in its own directory and restores the backup if the installed copy fails its check. The CLI leaves your configuration, sessions and drafts alone. On Windows a PowerShell helper waits for the CLI to exit before replacing the file. A `pending` result means you should confirm the version with `devolve --version`. Close other running copies before updating.

## Try an existing build locally

```sh
devolve doctor
devolve init ./build/web --name "My Game"
devolve serve ./build/web --open
```

`doctor` checks the selected host configuration, local credential key, saved publisher session and Chrome availability. It works offline and leaves saved credentials unchanged. Missing sign-in and optional browser support are warnings. Use `doctor --require-login --json` to fail a script when the session is missing or expired. Run `whoami` to try a refresh.

`init` validates the build and creates `devolve.json` once. Skip this step for a game with an existing manifest. Omit `--name` to use the folder name or project name. Use `--entry pages/start.html` to choose the entry page explicitly. The default is `index.html` or the first HTML file in sorted order. Keep the manifest in your build inputs so it survives a clean rebuild.

`serve` binds to `127.0.0.1` on a free port. Use `--port 8080` to choose a port and `--open` to launch your default browser. Both `init` and `serve` default to the current directory. Neither needs a login or uploads files.

Use the full URL printed by `serve`. It includes a random path for this run. Use relative asset paths. The server exposes only validated release files, excluding the manifest and ignored files. Refresh the game page to load a new build. If validation fails, fix the build and refresh again. Press Ctrl+C to stop.

For automation, `serve --non-interactive --json` writes one startup object containing `url` and `entry`, then runs until stopped. The local preview runs the browser client in a sandbox. Use a public `preview` to test the player bridge, hosted workers and other platform services.

## Publish a build

The CLI defaults to `https://api.devolve.gg`. For another installation, run `devolve set-host https://api.example.com` with the operator’s API origin. The CLI discovers that host’s endpoints and saves the selection in `~/.config/devolve/config.json`. To switch back, run `devolve set-host https://api.devolve.gg`. Use `DEVOLVE_CONFIG_DIR` to select a different local configuration directory.

```sh
devolve login
devolve whoami
devolve check ./build/web
devolve preview ./build/web --json
devolve publish DRAFT_ID --yes
devolve status GAME_ID
```

`login` prompts for your AT Protocol handle and opens your account's OAuth authorization server in a browser. Use `login --no-browser` to open the printed link yourself on the machine running the CLI. You can also pass the handle as an argument. The callback returns to a temporary loopback listener. PKCE and DPoP stay with the CLI. `whoami` shows the active host and publisher identity. Running `set-host` again selects the session and previews for that installation. `logout` clears the active installation's session and requests revocation if the issuer supports it.

`check` checks the folder and worker ABI locally and lists any files over 50 MiB. `preview` uploads blobs directly to the build PDS, creates a public, immutable release, and checks that the worker runtime can load declared world or rules modules.

Both commands scan `devolve.json` and every release file locally for recognizable credentials, including plain-text keys embedded in binary assets up to 256 MiB. A match stops the command before build upload. The diagnostic identifies the file and rule and omits the matched value. The scanner reads the stored bytes directly, so compressed or encrypted contents can hide credentials. Keep private data outside the build folder.

Run `devolve preview ./build/web --dry-run --json` for an offline upload plan. It validates the same build, shows listing metadata and reports paths, sizes and blob CIDs under `assets`. `bytes` counts all files and `maxUploadBytes` counts each distinct blob once. Existing blobs on the selected repository may reduce the actual transfer. A dry run skips login, network requests, draft creation and screenshot capture. A public preview still checks repository limits and hosted service availability.

Choose where to upload the entire bundle when you preview it.

| Command | Build record and file blobs |
| --- | --- |
| `devolve preview ./build/web` | The signed-in publisher's repo. |
| `devolve preview ./build/web --upload-bundle-to pds.devolve.gg` | Your account on that PDS if you are already signed in there, otherwise a linked storage account when using the official service. |
| `devolve preview ./build/web --upload-bundle-to pds.studio.example` | An account on that PDS. Enter its handle when prompted, or pass `--handle ACCOUNT`. The CLI verifies the account’s PDS before uploading. |

If your own PDS rejects a file as too large, the interactive CLI asks which PDS should store the entire bundle. Press Enter to accept `pds.devolve.gg` or enter another PDS. With an explicit destination, `--json`, or no terminal, preview returns the size error and retry guidance. Self-hosters can set `storagePds` in the host discovery document to the HTTPS origin of their linked storage PDS. That PDS becomes the suggested destination for that host.

Before previewing, set `name` in `devolve.json`. Use the `draftId` returned by `preview` for `DRAFT_ID`. The CLI saves the normalized listing and its images locally alongside the build reference. Editing, rebuilding, or deleting the folder leaves that draft unchanged. Run preview again to review new edits or to replace a preview from an older CLI that did not save its listing.

`publish` verifies the saved images, the remote build CID, and the previous catalog CID before updating the signed-in publisher's listing. The release ID and full build AT URI still work when they identify exactly one saved draft. If several drafts share a release, use the exact draft ID. `status GAME_ID` includes the latest draft ID.

`publish` promotes the preview for that game ID using the catalog record's previous CID. The stable play URL survives updates. To update a listing from a different folder or checkout, pass its game ID to `preview --game GAME_ID`. To reuse one build across listings, pass `--game GAME_ID` to disambiguate promotion. The directory may take time to index repository writes. To withdraw a listing, run `unpublish GAME_ID --yes` (optionally pass `--expect-cid LISTING_CID` from `status` to guard against concurrent updates). Existing public records and retained match releases have their own lifetimes.

## Find saved drafts

Use `devolve preview --list` or `devolve preview --list --game GAME_ID --json`. The list uses the saved publisher identity for this installation without refreshing the session or reading the repository. Drafts are newest first and remain available after publication. Review the link and use the exact `draftId` to publish. To see which build is live, run `devolve releases GAME_ID`.

## Manage published releases

```sh
devolve games --json
devolve releases GAME_ID --json
devolve rollback GAME_ID --to RELEASE_ID --expect-cid CURRENT_LISTING_CID --yes
```

`games` reads the signed-in publisher’s catalog directly from their PDS. Each page contains up to 50 records. Pass `--cursor CURSOR` with the returned `nextCursor` to continue.

`releases` checks the current listing and shows publications this CLI has seen for the same game, account and host. The current row appears first. `observedAt` is the first time this installation recorded that publication. Older releases and changes made on other machines can be missing. A preview becomes eligible for rollback only after publication.

Review the target preview URL. Use the target row’s `release` or its exact `listingCid` for `--to`. Use the top-level current `listingCid` for `--expect-cid`. Rollback checks the original build repository, manifest, pinned CID and worker readiness, then conditionally updates only the build reference, version label and modification time. The game URL, listing text and images stay in place. If the target had no version, rollback removes the version label.

If a concurrent update changes the listing, run `releases` again and review it before retrying. If the earlier build is unavailable, use `preview FOLDER --game GAME_ID` with a copy of the old build and publish the resulting draft.

## Help and automation

Use `devolve help preview` or `devolve agent publish --help` for command-specific options. Global options (`--config PATH`, `--json` and `--non-interactive`) work before or after the command. Put command-specific options after the command name.

```sh
devolve --non-interactive check ./build/web --json
devolve --non-interactive preview ./build/web --json
devolve --non-interactive publish DRAFT_ID --yes --json
```

Use the same configuration directory and credential key as the interactive sign-in. The last command publishes the exact draft you reviewed. Both `publish` and `unpublish` require `--yes`.

- `--json` writes one JSON object to standard output. Progress and sign-in links go to standard error. The CLI skips terminal prompts, but browser approval and screenshot capture can still run.
- `--non-interactive` prevents prompts and browser launches. The CLI can reuse and refresh existing sessions. Login, fresh storage approvals, screenshot capture and agent publication require an interactive run. Use `agent publish RECORD --check` to validate a record in automation.
- `--no-browser` prints a sign-in link for manual approval and waits for the callback.

Exit status 0 means success or help. Status 1 means failure. Status 2 indicates a completed check that returned `ok: false`. A JSON failure includes a stable `code`, a human-readable `error` and sometimes a `detail` object.

| Code | How to respond |
| --- | --- |
| `usage`, `invalid_input` | Check command options and input files. |
| `auth_required`, `auth_failed`, `forbidden` | Check the account and permissions, then sign in again if needed. |
| `interaction_required`, `confirmation_required` | Complete the approval interactively or confirm a reviewed action with `--yes`. |
| `conflict` | Check `status` and review the current listing before trying again. |
| `blob_limit` | Select a PDS that can accept the entire build. |
| `busy`, `network`, `timeout` | Wait for the other command or check connectivity, then verify the result before retrying. |
| `storage`, `state` | Check local files, permissions, credential access and the selected installation. |
| `publish_failed`, `internal` | Inspect the error and any detail before retrying. |

## Session storage

The CLI encrypts publisher OAuth tokens, DPoP keys, build account grants and hosted storage sessions with AES-256-GCM. It encrypts a legacy plaintext credential on first use. The key lives in macOS Keychain, Windows Credential Manager or the Linux Secret Service. On Linux, install `libsecret-tools` and unlock the desktop keyring.

For headless use, set `DEVOLVE_CREDENTIAL_KEY_FILE` to an absolute path to a regular file containing 32 random binary bytes, supplied by your secret manager. Restrict the file to your account (`chmod 600` on Unix) and keep it outside the game folder and CLI state directory. Use the same key for every invocation. Missing or invalid keys stop authenticated operations. The CLI never switches to plaintext storage.

Use `login --no-browser` to print the authorization URL manually. Keep this output out of shared logs.

## Capture screenshots during preview

Run `devolve preview ./dist --capture` with Chrome or Chromium installed. Set `CHROME_EXECUTABLE` to the browser executable if the CLI cannot find it. The CLI saves the public preview before opening a temporary browser profile. It samples the game tab every two seconds for 30 seconds, restarting the timer once on first interaction. Close the window early to finish. Leaving the preview stops capture.

The local picker shows up to eight distinct 1280 × 720 JPEGs. Click a thumbnail to enlarge it, select captions in gallery order, and copy the generated command. It includes the draft ID, game ID and `--capture-id` so a later capture cannot silently change the selection. On Windows, paste it into PowerShell.

```sh
devolve publish DRAFT_ID --screenshots 3,1 --yes
```

The shorter command above selects shots 3 and 1 from the capture associated with that draft. Omit `--screenshots` to use the usual listing metadata. The CLI skips capture if the manifest declares `screenshots` (even an empty list) or the listing already has a gallery. It preserves the icon. Selected shots go to the listing owner's PDS, including when a different account stores the build.

Review images for chat, names and other private information. The CLI stores candidates under the private CLI state directory outside the build. It removes the capture after successful publication and clears abandoned captures after seven days on a later CLI run. A failed capture leaves the preview usable. With `--json`, the game window still opens and the result includes `review`, `captureId` and `screenshotCount` on success or `captureWarning` on failure. Open the review file yourself in this mode. Use `--no-browser` only without `--capture`.

## Publish a player-authored record

Run `devolve agent publish record.json --client URL --check` with the
release-specific URL from the game. When the player is ready, run it without
`--check` and show them the browser approval link. The command uses a separate
temporary OAuth session for the release. Use `--handle` for a specific account.
The CLI returns the record URI and CID after writing to the player's PDS.

`dart run tool/bundle_agent.dart --target darwin-arm64 --output PATH` builds a
standalone download for Apple Silicon on a matching host. Use the corresponding
target on Intel Mac or Windows. Release CI builds and verifies all six packages on native hosts. Use the same public `GAME_ORIGIN` and `PUBLISHER_ORIGIN` for all targets.

## Verify a CLI release

Keep the version in `pubspec.yaml` and `lib/src/version.dart` in sync. Each new ZIP contains `release.json` with format, target, version and revision. The target entries in `downloads.json` retain `file` and `sha256` and include the format, version and revision from each archive. Older prebuilt ZIPs retain their original unversioned entries.

After building a native ZIP, run `dart run tool/verify_bundle.dart OUTPUT_DIRECTORY` on the same host. This executes the packaged CLI, so use it only with trusted builds. CI checks the ZIP checksum and compares the packaged executable’s version, target and source revision with the manifest.

## Automated update signing

A protected version tag (for example `v1.2.3`) or a manual run of **Build and check Devolve** on `master` can produce the `publisher-cli-release` artifact after CI passes and maintainers approve both signing jobs. See the [release protection checklist](../../.github/RELEASE_SECURITY.md). Publish the six ZIPs, `downloads.json`, `downloads.json.sig`, `release-keys.json` and `release-keys.json.sig` together under `/agents/publish/`. Preserve exact bytes. Publish bootstrap digests separately through a trusted channel. Ordinary pushes and pull requests skip signing.

The checkout contains only public trust material in `apps/publisher_cli/release/`. CI embeds `root.pub` in each CLI and checks the root signature on the authorization. The repository variable `DEVOLVE_UPDATE_PUBLIC_KEY` identifies the active release signer. The `cli-release` environment holds its base64 Ed25519 seed in `DEVOLVE_UPDATE_PRIVATE_KEY`. Only the signing step receives that secret. The signing job checks the attached key lists agree across all six builds and verifies the final manifest signature. Restrict who can push to `master` and `v*` tags or change workflows.

### Renew or rotate release keys

Run from `apps/publisher_cli` on the signing Mac with the latest published authorization checked out. Review the public keys independently. Each invocation signs a complete replacement list, increments its version and grants 180 days. Renew before the UTC expiry in `release/release-keys.json` even if no CLI version changes. Never issue different lists with the same version.

```sh
# Renew the current key
swift tool/release_root.swift authorize release "$CURRENT_PUBLIC_KEY"

# For a planned rotation, authorize both keys before changing the signer
swift tool/release_root.swift authorize release "$CURRENT_PUBLIC_KEY" "$NEW_PUBLIC_KEY"

# After switching signers, or immediately for emergency revocation
swift tool/release_root.swift authorize release "$NEW_PUBLIC_KEY"
```

These commands describe separate operations. For planned rotation, commit and ship the overlapping authorization first. Change the release secret and public variable together outside an active build, then publish and verify a release signed by the new key. Ship the final authorization to revoke the old key. For compromise, skip overlap and replace the affected signer immediately. No intermediate CLI install is required.

The CLI remembers the highest accepted authorization version and digest per root in the CLI configuration directory, including on `update --check`. An older list or different list at the same version is rejected. The build also embeds a minimum version and digest for fresh installs. A client that has never seen a revocation may still accept an earlier valid list until expiry. Expiry blocks verified updates until a fresh list is served. Changing or losing the root requires a new trusted installation.

### Root backup and recovery

The signing Mac stores the encrypted root seed in `~/Library/Application Support/Devolve/CLI Signing/root.aesgcm`. The generic password named `Devolve CLI root recovery` in macOS Keychain holds the base64 AES-256 key. The account is the public root. Keep an off-device copy of the encrypted file and back up the recovery password separately in an approved vault. Both are needed after loss of the Mac. Never put either in the checkout or GitHub Actions.

To restore on a trusted Mac, place the encrypted file at the same path with owner-only permissions. Restore the generic password in the login Keychain under the same service and account. The tool verifies the decrypted public key before signing. Use `init` only when creating a new independent trust root on a Mac without an existing backup.

### Manual signing

For an independent channel, generate a dedicated release seed outside the checkout. Derive its public key with `dart run tool/sign_release.dart --public-key < "$SEED_FILE"`. On the root signing Mac, run `swift tool/release_root.swift init NEW_DIRECTORY "$PUBLIC_KEY"` once. Transfer only that public directory to the build and release machines.

Set `DEVOLVE_UPDATE_TRUST_DIR` to the public directory when building, verifying and signing. Supply the authorized public release key in `DEVOLVE_UPDATE_PUBLIC_KEY`. Review the native archives and the assembled manifest, then run `dart run tool/sign_release.dart build/release < "$SEED_FILE"` in the matching release checkout. The signer verifies the authorization, key, archive digests and metadata before writing the detached signature.

## macOS release signing

Build jobs run without Apple credentials. A separate `cli-apple` job signs the verified native builds and submits them for notarization without checking out repository code or running the downloaded executables. The `cli-release` job requires both notarized ZIPs. Missing credentials or failed notarization stop the release.

Configure these **environment secrets** in `cli-apple`. Keep the original credentials in an independent secure store.

| Secret | Value |
| --- | --- |
| `APPLE_MACOS_SIGNING_P12` | Base64 PKCS#12 containing the Developer ID Application certificate and private key |
| `APPLE_MACOS_SIGNING_P12_PASSWORD` | PKCS#12 password |
| `APPLE_MACOS_SIGNING_IDENTITY` | Developer ID Application identity |
| `APPLE_NOTARY_API_KEY` | Base64 App Store Connect API private key |
| `APPLE_NOTARY_KEY_ID` | App Store Connect key ID |
| `APPLE_NOTARY_ISSUER_ID` | App Store Connect issuer ID |
