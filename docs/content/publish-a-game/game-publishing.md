---
title: Publish your first game
description: Preview your browser game locally, upload a public preview, and publish its play link.
---

Say you've built a browser-based chess game and you want other people to play
it. The folder containing your `index.html`, scripts and game assets is your
**build**. Your **listing** gives the game a title, artwork and play link, and
points to whichever build is currently live.

You can upload and publish through the
[publisher web portal](https://devolve.gg/publish/) or from your terminal with
the **Devolve Publisher CLI**. Choose the [portal](#upload-a-zip-in-the-publisher-portal)
for a ZIP or the [CLI](#1-install-the-cli) for a local build folder.

## How AT Protocol accounts work

Your publisher account owns your game listing. If you already use Bluesky,
you have an AT Protocol account. Enter your handle, such as `yourname.bsky.social`,
in the [publisher portal](https://devolve.gg/publish/) and select **Continue**.
You can also use a handle from another AT Protocol provider.

If you have a Devolve invite code, select **Create a Devolve account** in the
portal and choose a handle. Your provider handles registration and sign-in,
then asks you to authorize the portal to publish on your behalf.

Each account has a permanent identifier called a DID. Your listing stays
under that DID even if you change your handle. Use the same account to
publish updates or withdraw the game.

## Upload a ZIP in the publisher portal

1. Zip the contents of your browser build, including scripts and assets. You
   can also zip the build folder itself. Leave out source files, credentials
   and anything you want to keep private.
2. Select **Publish new game** or open an existing game. Enter the game name,
   choose the ZIP and select **Upload**. The portal unpacks the ZIP in your
   browser and checks the build before uploading the individual files.
3. Use **Choose cover** and **Add screenshot** in the header. Select a
   thumbnail to replace or remove that image. The cover can be up to 256 KiB.
   You can add up to eight screenshots of 1 MiB each. Use PNG, JPEG or WebP.
4. Select **Review listing** and open the game preview. Once you've tested
   it, confirm that it runs and select **Publish game** or **Publish changes**.

The entry page is the HTML file the browser opens first. The SDK reads
`entry` from `devolve.json` at the build root. If you omit it, the SDK uses
`index.html` or the first HTML file in alphabetical path order. For example,
use `{"format": 1, "entry": "pages/play.html"}` to start on a specific page.

The portal stores the build record and files in your publisher account's
repository. Uploading creates a public preview. Publishing updates the
listing to point to that build. Your previous build stays live until then.
For provider upload limits and separate build storage, see the
[Publisher CLI guide](/docs/publisher-cli/).

## 1. Install the CLI

The following CLI steps assume your build is in `./dist`.

### macOS / Linux

```sh
curl -fsSL https://raw.githubusercontent.com/devolve-gg/devolve_sdk/master/install.sh | sh
```

### Windows (PowerShell)

Install OpenSSL 3 or use the copy bundled with Git for Windows. The installer uses it to verify the signed release manifest. [OpenSSL signature verification](https://docs.openssl.org/3.3/man1/openssl-pkeyutl/)

```powershell
irm https://raw.githubusercontent.com/devolve-gg/devolve_sdk/master/install.ps1 | iex
```

*(The CLI targets `https://api.devolve.gg` by default; run `devolve set-host <url>`
for a self-hosted installation, or `devolve update` later to install signed CLI
updates.)*

## 2. Try your build locally

Test your folder in a local browser before signing in (skip `init` if `./dist`
already has a `devolve.json` manifest):

```sh
devolve init ./dist --name "My Chess Game"
devolve serve ./dist --open
```

`init` inspects your files and writes a starter `devolve.json` (pass
`--entry pages/play.html` if your entry page isn't `index.html`). `serve` runs
the browser client locally so you can verify relative asset paths like
`pieces/knight.glb`.

## 3. Preview and publish

Customize `devolve.json` with your game's display metadata:

```json
{
  "format": 1,
  "name": "My Chess Game",
  "tagline": "Two-minute blitz chess.",
  "icon": "icon.png",
  "tags": ["board", "strategy"],
  "players": { "min": 2, "max": 2 }
}
```

Sign in with your AT Protocol handle, upload a public preview, try the printed
preview link in your browser, and publish the reviewed draft:

```sh
devolve login
devolve preview ./dist
devolve publish DRAFT_ID --yes
```

Replace `DRAFT_ID` with the ID printed by `devolve preview`.

## Updating your game

Keeping the Build separate from the Listing makes it easy to update your Game. You can upload a new Build with `devolve preview ./dist` and playtest it in your browser while everyone else keeps playing the current release. When you're happy with it, run `devolve publish DRAFT_ID --yes` to point the Listing at the new Build - your game's public play link stays the same, and players keep their bookmarks.

## Add a referee or physics to your game

Once you enable Managed Realtime for your game (in the portal or with
`devolve realtime enable GAME_ID`), you can use Devolve's managed [Relay service](/docs/relay/),
[Physics Service](/docs/realtime-physics/) or [WebAssembly runtime](/docs/custom-wasm/).

## Next steps

- Need rollbacks, automated gameplay screenshot capture, CI `--json` scripting,
  or linked storage for large 3D builds? See
  **[Publisher CLI & devolve.json](/docs/publisher-cli/)**.
- See how your published listing is indexed in
  **[Games hub & catalog](/docs/games-hub/)**, or check
  **[Licensing](/docs/licensing/)** for how your game code and assets keep your
  chosen license.
