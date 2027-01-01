---
title: Authenticating
description: Set up the SDK, let players jump straight in as guests, sign in with an AT Protocol handle, and migrate guest data later.
---

In Devolve, every player interacts with your game through an `AuthenticatedUser`. Each user has their own AT Protocol DID and repository, which lets them join multiplayer Worlds and save data to their own account.

Players don't have to sign up before trying your game. You can start them off with an invisible guest account on launch, then let them link a permanent AT Protocol account later without losing their progress.

## Initialize the SDK

Once you've [installed the SDK](/docs/sdk/#installing-the-sdk), create a single `Devolve` instance for your game and pass in your game's catalog AT URI.

If your game is hosted on `devolve.gg` or a self-hosted Game CDN, the SDK picks up the right service URLs automatically. If you host your game on an external domain or run your own backend, you can override `appView`, `realtimeOrigin`, or `playUrl` here.

### Dart

```dart
import 'package:devolve_core/devolve_core.dart';

final devolve = Devolve(
  game: 'at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/3k2a222222223',
);
```

### TypeScript

```ts
import { Devolve } from 'devolve-sdk';

const devolve = new Devolve({
  game: 'at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/3k2a222222223',
});
```

## Start as a guest

Call `signInAsGuest()` as soon as your game loads so players can start playing right away.

On a player's first visit, the SDK creates a guest account with its own DID and stores a recovery key in the browser's encrypted storage. When the player comes back later, the SDK reuses or recovers that same guest account automatically. Dart Web also accepts an explicit store through `accountStore: encryptedBrowserGuestAccountStore(passphrase: passphrase)`. Use the same passphrase to reopen it.

### Dart

```dart
final user = await devolve.signInAsGuest();
print('${user.did} (guest: ${user.isGuest})');
```

### TypeScript

```ts
const user = await devolve.signInAsGuest();
console.log(user.did, user.isGuest);
```

Because the recovery key lives in the browser, clearing browser storage will lose access to that guest account. Once a guest has saved items or progress worth keeping, prompt them in your UI to link a permanent account.

If your AppView requires a challenge to create guest accounts, pass the fresh token from your challenge provider to `signInAsGuest(challengeToken: token)` in Dart or `signInAsGuest({ challengeToken: token })` in TypeScript. Returning guests sign in with their stored device key.

## Sign in with an existing account

Players who already have an AT Protocol handle can sign in with `signIn`. This works with `devolve.gg`, Bluesky, custom domains, or any self-hosted PDS. The SDK looks up the handle's DID document and redirects the player through their own account provider's login screen.

In a browser, call `signIn` from a button or another user gesture so the SDK can open the sign-in window. The provider shows the game's name and asks for permission to write `gg.devolve.world` and the `playerCollections` declared in `devolve.json`, upload blobs, and request a Devolve session. The browser holds the OAuth grant and sends record and blob writes directly to the player's PDS. AppView verifies a short-lived PDS-signed proof and issues the session the SDK uses for play tickets and guest linking.

### Dart

```dart
final user = await devolve.signIn(handle: 'alice.example.com');
```

### TypeScript

```ts
const user = await devolve.signIn({ handle: 'alice.example.com' });
```

Call `await devolve.currentUser()` to check for an active session. Permanent sign-in is held by the current SDK instance. After a reload, `currentUser()` can still restore the stored guest account.

### Signing out

Call `await devolve.signOut()` to end the active player session. This invalidates the current user object, cancels pending sign-ins and revokes the active and saved guest AppView sessions. It keeps the guest recovery key so the same device can recover its guest account. To forget that account on a shared device, use `await devolve.signOut(clearGuest: true)` in Dart or `await devolve.signOut({ clearGuest: true })` in JavaScript. Deleting the only copy of a recovery key can permanently remove access to guest progress.

Upgrade AppView before shipping this SDK. The client calls `POST /ident/logout` with each AppView bearer. If the server cannot confirm logout, the SDK reports an error after local cleanup. Existing play tickets expire separately. The SDK does not sign the user out of their AT Protocol provider or revoke credentials that an application manages independently.

## Link a guest and transfer game records

When a guest player is ready to attach a permanent AT Protocol handle, call `linkAccount` on their guest user.

Pass `migrateCollections` to copy their saved records and blobs to the permanent account under the same record keys. The SDK proves control of the guest recovery key and confirms the DID link with AppView before deleting source records. Pass `deleteSource: false` to keep both copies. Omit `migrateCollections` to record the link without moving records.

### Dart

```dart
final permanentUser = await guestUser.linkAccount(
  handle: 'alice.example.com',
  migrateCollections: ['com.example.chess.pieceSet'],
);
```

### TypeScript

```ts
const permanentUser = await guestUser.linkAccount({
  handle: 'alice.example.com',
  migrateCollections: ['com.example.chess.pieceSet'],
});
```

## External web hosting

The Game CDN supplies the OAuth client URL and callback for published games. On an external site, pass `oauthClientId` to `Devolve` and serve public AT Protocol OAuth client metadata at that HTTPS URL. Set `token_endpoint_auth_method` to `none`, enable DPoP, and list a same-origin callback in `redirect_uris`. Request `atproto`, `repo:gg.devolve.world`, the specific `repo:<nsid>` game collections, `blob:*/*`, and `rpc:gg.devolve.auth.createSession?aud=did:web:<your-appview-host>%23devolve` (if your AppView uses a non-default port, note that `playerRepositoryScopes` currently double-encodes `:` as `%253A`).

Run `completePlayerOAuthCallback()` from `devolve-sdk` or `devolve_core` on the callback page. For loopback development, you can pass an `http://localhost` client ID with encoded `redirect_uri` and `scope` parameters. Use the same loopback origin for the game and callback. [AT Protocol OAuth client metadata](https://atproto.com/specs/oauth#client-id-metadata-document)

## Self-hosted AppView and custom sign-in

Include the Game CDN or external game's origin in AppView's `allowedOrigins`. For Game CDN frames using the identity and multiplayer APIs, include the literal `null` origin in a configured allowlist. Enable `ident.linkBlueskyGuests` for account linking and configure play-ticket signing for managed multiplayer. [Self-hosting configuration](/docs/self-hosting/)

Set `serverSideOAuth: true` to use the optional AppView OAuth flow in a browser. Desktop Dart uses that flow by default with a local browser callback. The fallback requires AppView OAuth configuration and uses AppView for permanent-account repository requests. [Enable AppView OAuth](/docs/self-hosting/#enable-appview-oauth)

For native mobile or custom sign-in, supply `onSignIn` or `onLinkAccount`. Pass the verified permanent account's AppView bearer as `appViewSession` when creating `PlayerSession.authorized` in Dart or `Devolve.authorizedPlayer` in TypeScript. The SDK uses that bearer for linking and managed multiplayer tickets.
