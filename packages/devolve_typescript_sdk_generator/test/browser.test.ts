import assert from 'node:assert';
import { createHash, createPublicKey, verify } from 'node:crypto';
import { existsSync, readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import process from 'node:process';
import { test } from 'node:test';

import playwright from '../../../tool/integration/node_modules/playwright/index.js';

const { chromium } = playwright;

const BASE32_ALPHABET = 'abcdefghijklmnopqrstuvwxyz234567';

function rawCid(bytes: Uint8Array): string {
  const digest = createHash('sha256').update(bytes).digest();
  const raw = Uint8Array.from([0x01, 0x55, 0x12, 0x20, ...digest]);
  let out = 'b';
  let buffer = 0;
  let bits = 0;
  for (const byte of raw) {
    buffer = (buffer << 8) | byte;
    bits += 8;
    while (bits >= 5) {
      bits -= 5;
      out += BASE32_ALPHABET[(buffer >>> bits) & 0x1f];
    }
  }
  if (bits > 0) {
    out += BASE32_ALPHABET[(buffer << (5 - bits)) & 0x1f];
  }
  return out;
}

test('the generated ESM works in Chrome', async () => {
  const script = readFileSync(new URL('../build/index.js', import.meta.url), 'utf8');
  let mints = 0;
  const server = createServer((request, response) => {
    if (request.url === '/ident/play-ticket') {
      mints++;
      response.writeHead(200, { 'Content-Type': 'application/json' });
      response.end(JSON.stringify({ ticket: 'fixture' }));
    } else if (request.url === '/sdk.js') {
      response.writeHead(200, { 'Content-Type': 'text/javascript' });
      response.end(script);
    } else {
      response.writeHead(200, { 'Content-Type': 'text/html' });
      response.end('<!doctype html><title>Devolve npm SDK test</title>');
    }
  });
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  try {
    const { port } = server.address() as { port: number };
    const browser = await chromium.launch({ channel: process.env.CHROME_CHANNEL ?? 'chrome' });
    try {
      const page = await browser.newPage();
      await page.routeWebSocket(/\/play\/fixture/, (socket) => {
        socket.send(Buffer.from([0xff, 0x01]));
        socket.onMessage((data) => {
          if (typeof data !== 'string') socket.send(data);
        });
      });
      const origin = `http://127.0.0.1:${port}`;
      await page.route('**/ident/nonce?*', route => route.fulfill({ json: { nonce: 'nonce' } }));
      await page.route('**/ident/recover', route => route.fulfill({ json: {
        did: 'did:plc:fixture', handle: 'fixture.invalid', session: 'renewed-session',
        sessionExpiresAt: new Date(Date.now() + 60_000).toISOString(),
        pdsUrl: origin, accessJwt: 'guest-pds-token',
      } }));
      const recordUri = 'at://did:plc:fixture/com.example.chess.progress/main';
      let value: unknown;
      await page.route('**/xrpc/com.atproto.repo.*', async route => {
        assert.equal(route.request().headers().authorization, 'Bearer guest-pds-token');
        if (route.request().method() === 'POST') {
          value = route.request().postDataJSON().record;
          return route.fulfill({ json: { uri: recordUri, cid: 'first' } });
        }
        return value
          ? route.fulfill({ json: { uri: recordUri, cid: 'first', value } })
          : route.fulfill({ status: 400, json: { error: 'RecordNotFound' } });
      });
      const blobCid = 'bafkreiecrd5gcsai5ryeccqiicxp55qjhd6om6qnyaftzksz42372wafu4';
      await page.route('**/xrpc/com.atproto.repo.uploadBlob', route => {
        assert.equal(route.request().headers().authorization, 'Bearer guest-pds-token');
        assert.deepEqual([...route.request().postDataBuffer()!], [255, 0, 7]);
        return route.fulfill({ json: { blob: { $type: 'blob', mimeType: 'application/octet-stream',
          ref: { $link: blobCid }, size: 3 } } });
      });
      const otherDid = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
      let publicReads = 0;
      await page.route('https://plc.directory/**', route => route.fulfill({
        json: { id: otherDid, service: [{ id: '#atproto_pds', type: 'AtprotoPersonalDataServer',
          serviceEndpoint: 'https://other-pds.example.com' }] },
      }));
      await page.route('https://other-pds.example.com/**', route => {
        const request = route.request();
        assert.equal(request.headers().authorization, undefined);
        assert.equal(new URL(request.url()).searchParams.get('repo'), otherDid);
        publicReads++;
        if (publicReads === 1) return route.fulfill({ status: 503, body: 'Unavailable' });
        if (publicReads === 2) return route.fulfill({ status: 400, json: { error: 'RecordNotFound' } });
        return route.fulfill({ json: {
          uri: `at://${otherDid}/com.example.chess.move/match42.2`, cid: 'move-version',
          value: { $type: 'com.example.chess.move', move: 'e7e5' },
        } });
      });
      await page.goto(`http://127.0.0.1:${port}`);
      const worlds = await page.evaluate(async () => {
        const sdk = await import(new URL('/sdk.js', location.href).href) as typeof import('devolve-sdk');
        const { WorldHosting, WorldStatus, encodeWorldRecord, decodeWorldRecord } = sdk;
        const world: import('devolve-sdk').WorldRecord = {
          game: 'at://did:plc:studio/gg.devolve.game.catalog/chess',
          listed: false,
          hosting: WorldHosting.Player,
          status: WorldStatus.Active,
          capacity: 4,
          allowedDids: ['did:plc:friend'],
          createdAt: '2026-12-12T10:00:00Z',
        };
        if (false) {
          // @ts-expect-error A string with the same spelling is not a hosting mode.
          encodeWorldRecord({ ...world, hosting: 'player' });
          // @ts-expect-error Status also requires an enum member.
          encodeWorldRecord({ ...world, status: 'active' });
        }
        const wire = encodeWorldRecord(world);
        const decoded = decodeWorldRecord(wire);
        const legacy = { ...wire };
        delete legacy.hosting;
        const rejected = [{ hosting: 'unknown' }, { status: 'unknown' }, { allowedDids: [] },
          { listed: 'true' }, { status: 'expired' }, { allowedDids: null }].every(change => {
          try { decodeWorldRecord({ ...wire, ...change }); return false; }
          catch { return true; }
        });
        return {
          values: [wire.$type, wire.listed, wire.hosting, wire.status],
          typed: decoded.listed === false &&
            decoded.hosting === WorldHosting.Player && decoded.status === WorldStatus.Active,
          legacy: decodeWorldRecord(legacy).hosting === undefined,
          frozen: [WorldHosting, WorldStatus].every(Object.isFrozen),
          rejected,
        };
      });
      assert.deepEqual(worlds, {
        values: ['gg.devolve.world', false, 'player', 'active'],
        typed: true, legacy: true, frozen: true, rejected: true,
      });
      const result = await page.evaluate(async () => {
        const sdk = await import(new URL('/sdk.js', location.href).href) as typeof import('devolve-sdk');
        let markInitialFrame!: () => void;
        const initialFrame = new Promise<void>((resolve) => { markInitialFrame = resolve; });
        const game = await sdk.Devolve.join({
          host: location.origin,
          worldKey: 'fixture',
          origin: location.origin,
          socketFactory(url, { origin }) {
            if (origin !== location.origin) throw new Error('Factory lost the origin');
            const socket = new WebSocket(url);
            socket.addEventListener('message', markInitialFrame, { once: true });
            return socket;
          },
        });
        await initialFrame;
        // Allow the SDK's stream callback to process the frame before listening.
        await new Promise((resolve) => setTimeout(resolve, 0));
        let initial: number[] = [];
        const offInitial = game.onBytes((bytes) => { initial = Array.from(bytes); });
        offInitial();
        const echo = await new Promise<number[]>((resolve) => {
          const off = game.onBytes((bytes) => {
            off();
            resolve(Array.from(bytes));
          });
          game.sendBytes(Uint8Array.of(0x00, 0xff, 0x07));
        });
        await game.close();

        const keys = await sdk.generateRecoveryKeyPair();
        const storage = sdk.indexedDbStorage('browser-test')!;
        const keystore = sdk.openKeystore({ storage, passphrase: 'fixture passphrase' });
        await keystore.save({
          ...keys, did: 'did:plc:fixture', handle: 'fixture.invalid',
          createdAt: new Date().toISOString(),
          session: { token: 'fixture', expiresAt: new Date(Date.now() + 60_000).toISOString() },
        });
        const reopened = sdk.openKeystore({
          storage: sdk.indexedDbStorage('browser-test')!,
          passphrase: 'fixture passphrase',
        });
        const wrong = sdk.openKeystore({ storage, passphrase: 'another passphrase' });
        const did = (await reopened.load())?.did;
        const rejectedWrongPassphrase = (await wrong.load()) === null;
        const account = await sdk.deviceAccount.create({ host: location.origin, keystore: reopened });
        const collection = 'com.example.chess.progress';
        const openProgress = (player: import('devolve-sdk').PlayerSession) => player.publicRecords(collection);
        const binary = Uint8Array.of(255, 0, 7);
        const blob = await account.uploadBlob(binary, 'application/octet-stream');
        const slots = await openProgress(account);
        const empty = await slots.load('main');
        await slots.save('main', { level: 7 }, { createOnly: true });
        const saved = await slots.load('main');
        const signedIn = sdk.Devolve.authorizedPlayer({
          did: account.did, pdsUrl: location.origin,
          async fetch(url, init) {
            const request = new Request(url, init);
            if (request.url.endsWith('uploadBlob')) {
              const bytes = new Uint8Array(await request.arrayBuffer());
              if (!bytes.every((v, i) => v === binary[i]) || bytes.length !== binary.length)
                throw new Error('Unexpected OAuth upload bytes');
              return Response.json({ blob });
            }
            const body = await request.json();
            if (request.redirect !== 'error' || body.swapRecord !== 'first' ||
                body.record.level !== 8 || body.record.$type !== collection)
              throw new Error('Unexpected OAuth request');
            return Response.json({ error: 'InvalidSwap' }, { status: 400 });
          },
        });
        const signedBlob = await signedIn.uploadBlob(binary, blob.mimeType);
        if (signedBlob.ref.$link !== blob.ref.$link) throw new Error('Unexpected OAuth upload CID');
        const authorized = await openProgress(signedIn);
        let conflict: unknown;
        try { await authorized.save('main', { level: 8 }, { expectedCid: saved!.cid }); }
        catch (error) { conflict = (error as { code?: string }).code; }
        const opponent = sdk.Devolve.publicRepo('did:plc:bbbbbbbbbbbbbbbbbbbbbbbb');
        const moves = opponent.collection('com.example.chess.move');
        if ('save' in moves) throw new Error('Unexpected write method on public reader');
        if (sdk.parseBlob(blob).ref.$link !== blob.ref.$link) {
          throw new Error('parseBlob lost the blob CID');
        }
        let invalidBlobRejected = false;
        try { sdk.parseBlob({ malformed: true }); }
        catch (_) { invalidBlobRejected = true; }
        if (!invalidBlobRejected) throw new Error('parseBlob accepted malformed data');
        const observed: unknown[] = [];
        await new Promise<void>((resolve) => {
          const stop = moves.watch('match42.2', record => {
            observed.push(record?.value.move ?? null);
            if (record) { stop(); resolve(); }
          }, error => observed.push(error instanceof Error), 5);
        });
        await new Promise<void>(resolve => {
          const stop = moves.watch('match42.2', record => {
            if (record) { stop(); resolve(); }
          });
        });
        const streamReader = moves.watch('match42.2').getReader();
        const update = await streamReader.read();
        if (update.done || update.value?.value.move !== 'e7e5') {
          throw new Error('Unexpected record from the watch stream');
        }
        await streamReader.cancel();
        // Exercise the generated SDK against a chunked fetch response without Content-Length.
        const originalFetch = window.fetch;
        const stop = new AbortController();
        let scenario = 'valid';
        let reads = 0;
        window.fetch = async (input, init) => {
          const url = new URL(String(input));
          if (url.pathname !== '/xrpc/com.atproto.sync.getBlob') return originalFetch(input, init);
          if (init?.credentials !== 'omit' || init.redirect !== 'error' ||
              url.searchParams.get('cid') !== blob.ref.$link) throw new Error('Unexpected public request');
          reads++;
          const body = new ReadableStream<Uint8Array>({
            start(controller) {
              controller.enqueue(binary.slice(0, 2));
              if (scenario === 'abort') {
                const signal = init.signal!;
                signal.addEventListener('abort', () => controller.error(signal.reason));
                setTimeout(() => stop.abort(), 0);
              } else {
                controller.enqueue(scenario === 'oversize' ? binary : Uint8Array.of(scenario === 'invalid' ? 8 : 7));
                controller.close();
              }
            },
          });
          return new Response(body);
        };
        try {
          const downloaded = await opponent.readBlob(blob, 3);
          if (downloaded.length !== 3 || !downloaded.every((b, i) => b === binary[i]))
            throw new Error('Unexpected public bytes');
          for (scenario of ['invalid', 'oversize', 'abort']) {
            let code: unknown;
            try { await opponent.readBlob(blob, 3, scenario === 'abort' ? stop.signal : undefined); }
            catch (error) { code = (error as {code?: string}).code; }
            if (code !== (scenario === 'abort' ? 'cancelled' : 'invalid')) throw new Error('Unexpected outcome ' + code);
          }
          if (reads !== 4) throw new Error('Unexpected number of blob requests');
        } finally {
          window.fetch = originalFetch;
        }
        let sockets = 0;
        const denied = { url: 'wss://other.invalid/play/fixture',
          socketFactory() { sockets++; throw new Error('Unexpected socket'); } };
        const attempts = await Promise.allSettled([
          account.joinSession({ host: 'https://other.invalid', worldKey: 'fixture', socketFactory: denied.socketFactory }),
          sdk.Devolve.join({ ...denied, joinToken: 'fixture' }),
          sdk.Devolve.join({ ...denied, url: denied.url + '?invite=fixture' }),
        ]);
        await reopened.clear();
        return {
          initial, echo, did, rejectedWrongPassphrase, sockets, empty, level: saved?.value.level, conflict, observed,
          denied: attempts.every((r) => r.status === 'rejected'),
          cleared: (await reopened.load()) === null,
        };
      });
      assert.deepEqual(result, {
        initial: [0xff, 0x01], echo: [0x00, 0xff, 0x07], did: 'did:plc:fixture',
        rejectedWrongPassphrase: true, cleared: true, sockets: 0, denied: true,
        empty: null, level: 7, conflict: 'InvalidSwap', observed: [true, null, 'e7e5'],
      });
      assert.equal(mints, 0);
      assert.equal(publicReads, 5);
    } finally {
      await browser.close();
    }
  } finally {
    await new Promise<void>((resolve, reject) => {
      server.close((error) => error ? reject(error) : resolve());
    });
  }
});

test('world creation, discovery and private invitations in Chrome', { timeout: 30_000 }, async () => {
  const browser = await chromium.launch({ channel: process.env.CHROME_CHANNEL ?? 'chrome' });
  try {
    const page = await browser.newPage();
    const did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
    const origin = 'https://game.example.com';
    const sockets: URL[] = [];
    const reads: string[] = [];
    const records = new Map<string, { uri: string; cid: string; value: import('devolve-sdk').WorldRecord }>();
    await page.routeWebSocket(/^wss:\/\/server\.example\.com\/play\//, socket => {
      sockets.push(new URL(socket.url()));
      socket.send(Buffer.from([42]));
    });
    await page.route('**/*', async route => {
      const request = route.request();
      const url = new URL(request.url());
      if (url.pathname === '/') return route.fulfill({ contentType: 'text/html', body: '<!doctype html>' });
      if (url.pathname === '/sdk.js') {
        return route.fulfill({ contentType: 'text/javascript',
          body: readFileSync(new URL('../build/index.js', import.meta.url), 'utf8') });
      }
      if (url.pathname === '/ident/nonce') return route.fulfill({ json: { nonce: 'nonce' } });
      if (url.pathname === '/ident/recover') return route.fulfill({ json: {
        did, handle: 'fixture.invalid', session: 'renewed', pdsUrl: origin, accessJwt: 'guest-pds',
        sessionExpiresAt: new Date(Date.now() + 60_000).toISOString(),
      } });
      if (url.pathname === '/ident/play-ticket') {
        assert.equal(request.headers().authorization, 'Bearer renewed');
        const { hostDid, tid } = request.postDataJSON();
        assert.equal(hostDid, did);
        assert(records.has(tid));
        return route.fulfill({ json: { ticket: 'managed-' + tid } });
      }
      if (url.pathname === '/xrpc/com.atproto.repo.uploadBlob') {
        const bytes = route.request().postDataBuffer() ?? Buffer.alloc(0);
        const mimeType = route.request().headers()['content-type'] ?? 'application/octet-stream';
        return route.fulfill({
          json: {
            blob: {
              $type: 'blob',
              mimeType,
              ref: { $link: rawCid(bytes) },
              size: bytes.length,
            },
          },
        });
      }
      if (url.pathname === '/xrpc/com.atproto.repo.putRecord') {
        const { repo, collection, rkey, record, swapRecord } = request.postDataJSON();
        assert.equal(request.headers().authorization, record.hosting === 'managed' ? 'Bearer guest-pds' : 'DPoP local');
        assert.equal(repo, did);
        assert.equal(collection, 'gg.devolve.world');
        assert.equal(swapRecord, null);
        assert.match(rkey, /^[234567a-z]{13}$/);
        const uri = 'at://' + did + '/' + collection + '/' + rkey;
        records.set(rkey, { uri, cid: 'one', value: record });
        return route.fulfill({ json: { uri, cid: 'one' } });
      }
      reads.push(request.url());
      assert.equal(request.headers().authorization, undefined);
      assert.equal(request.headers().cookie, undefined);
      if (url.pathname.endsWith('/release.json')) {
        return route.fulfill({ json: {
          services: ['stateless-worker', 'stateful-worker'],
          worker: { module: 'game.wasm', world: { capacity: 4, callers: ['guest'], tickHz: 30 } },
          files: [{ path: 'game.wasm', blob: { ref: {
            $link: 'bafkreiecrd5gcsai5ryeccqiicxp55qjhd6om6qnyaftzksz42372wafu4',
          } } }],
        } });
      }
      if (url.pathname === '/v1/worlds') {
        return route.fulfill({ json: { items: [...records].map(([rkey, { uri, value }]) =>
          ({ did, rkey, uri, ...value })) } });
      }
      if (url.pathname === '/' + did) {
        return route.fulfill({ json: { id: did, service: [{ id: '#atproto_pds',
          type: 'AtprotoPersonalDataServer', serviceEndpoint: origin }] } });
      }
      if (url.pathname === '/xrpc/com.atproto.repo.getRecord') {
        return route.fulfill({ json: records.get(url.searchParams.get('rkey')!) });
      }
      return route.fulfill({ status: 404 });
    });
    await page.goto(origin);
    await page.context().addCookies([{ url: origin, name: 'session', value: 'private' }]);
    const result = await page.evaluate(async (did) => {
      const sdk = await import(new URL('/sdk.js', location.href).href) as typeof import('devolve-sdk');
      const player = sdk.Devolve.authorizedPlayer({
        did, pdsUrl: location.origin,
        async fetch(url, init) {
          const headers = new Headers(init.headers);
          headers.set('Authorization', 'DPoP local');
          return fetch(url, { ...init, headers });
        },
      });
      const options = {
        game: 'at://did:plc:cccccccccccccccccccccccc/gg.devolve.game.catalog/3k2a222222222',
        playUrl: location.origin + '/game', appView: location.origin, plcDirectory: location.origin,
        realtimeOrigin: 'https://server.example.com', hosting: sdk.WorldHosting.Publisher,
        async ticketProvider(hostDid: string, rkey: string) {
          if (hostDid !== did) throw new Error('Wrong ticket scope');
          return 'test-' + rkey;
        },
      };
      const client = player.worlds(options);
      if (false) {
        // @ts-expect-error The configured hosting mode is a WorldHosting enum member.
        player.worlds({ ...options, hosting: 'player' });
      }
      const world = await client.create({ listed: false, requireInvite: true,
        capacity: 2, allowedDids: ['did:plc:bbbbbbbbbbbbbbbbbbbbbbbb'] });
      const link = world.createInvite();
      const lobby = await client.create({ listed: true, capacity: 2 });
      const directory = sdk.Devolve.worlds(options);
      const found = await client.discover();
      const session = await directory.join(link);
      const first = await new Promise<number>(resolve => session.onBytes(bytes => resolve(bytes[0])));
      await session.close();
      const publicSession = await found[0].join();
      await publicSession.close();
      const keystore = sdk.openKeystore({ storage: sdk.memoryStorage() });
      await keystore.save({
        ...await sdk.generateRecoveryKeyPair(), did, handle: 'fixture.invalid', createdAt: new Date().toISOString(),
        session: { token: 'cached', expiresAt: new Date(Date.now() + 60_000).toISOString() },
      });
      const account = await sdk.deviceAccount.create({ host: location.origin, keystore });
      const managed = account.worlds({ ...options, hosting: sdk.WorldHosting.Managed,
        gateway: location.origin, ticketProvider: undefined });
      const hidden = await managed.create({ listed: false, capacity: 2 });
      const hiddenSession = await hidden.join();
      const resumed = new Promise<void>(resolve => hiddenSession.onEvent(event => {
        if (event.kind === 'reconnected') resolve();
      }));
      hiddenSession.dropConnection();
      await resumed;
      await hiddenSession.close();
      return {
        link, first, key: world.rkey, host: world.hostDid, lobbyKey: lobby.rkey, hiddenKey: hidden.rkey,
        discovered: found.length === 1 && found[0].uri === lobby.uri,
        typed: world.record.listed === false && world.record.status === sdk.WorldStatus.Active,
      };
    }, did);
    assert.equal(result.first, 42);
    assert.equal(result.discovered, true);
    assert.equal(result.typed, true);
    assert.equal(result.host, did);
    const link = new URL(result.link);
    assert.equal(link.searchParams.get('world'), did + '/' + result.key);
    assert.match(link.hash, /^#invite=[A-Za-z0-9_-]{43}$/);
    const secret = link.hash.slice(8);
    assert(!JSON.stringify([...records]).includes(secret));
    assert(!reads.join().includes(secret));
    assert.equal(sockets.length, 4);
    assert.equal(sockets[0].searchParams.get('invite'), secret);
    assert.equal(sockets[0].searchParams.get('ticket'), 'test-' + result.key);
    assert.equal(sockets[1].searchParams.has('invite'), false);
    assert.equal(sockets[1].searchParams.get('ticket'), 'test-' + result.lobbyKey);
    assert.equal(sockets[2].searchParams.get('ticket'), 'managed-' + result.hiddenKey);
    assert.equal(sockets[3].pathname, sockets[2].pathname);
    assert.equal(sockets[3].searchParams.get('session'), sockets[2].searchParams.get('session'));
    assert.equal(reads.filter(url => url.endsWith('/release.json')).length, 1);
  } finally {
    await browser.close();
  }
});

test('new Devolve({ game }) supports world lifecycle, world state, WorldConnection, player content, and Design Mode in Chrome', async () => {
  const script = readFileSync(new URL('../build/index.js', import.meta.url), 'utf8');
  const did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
  const pubDid = 'did:plc:cccccccccccccccccccccccc';
  const gameUri = `at://${pubDid}/gg.devolve.game.catalog/3k2a222222223`;
  const origin = 'https://play.example.com';
  const repo = new Map<string, { uri: string; cid: string; value: Record<string, unknown> }>();
  let seq = 0;

  const browser = await chromium.launch({ channel: process.env.CHROME_CHANNEL ?? 'chrome' });
  try {
    const page = await browser.newPage();

    // Mock stock-relay WebSocket for WorldConnection (/relay/<did>/<rkey>).
    await page.routeWebSocket(/\/relay\//, (socket) => {
      socket.onMessage((data) => {
        if (typeof data === 'string') return;
        const bytes = new Uint8Array(data);
        if (bytes[0] === 0xff && bytes.length === 1) {
          const didBytes = new TextEncoder().encode(did);
          const reply = new Uint8Array(3 + didBytes.length);
          reply[0] = 0xff;
          reply[1] = (didBytes.length >> 8) & 0xff;
          reply[2] = didBytes.length & 0xff;
          reply.set(didBytes, 3);
          socket.send(Buffer.from(reply));
          // Send join-ordered presence roster (zero player state).
          socket.send(Buffer.from(JSON.stringify({
            participants: [did, 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb'],
          })));
        } else if (bytes[0] === 0xff && bytes.length > 1) {
          const peerDid = new TextEncoder().encode('did:plc:bbbbbbbbbbbbbbbbbbbbbbbb');
          const body = bytes.slice(1);
          const reply = new Uint8Array(3 + peerDid.length + body.length);
          reply[0] = 0xff;
          reply[1] = (peerDid.length >> 8) & 0xff;
          reply[2] = peerDid.length & 0xff;
          reply.set(peerDid, 3);
          reply.set(body, 3 + peerDid.length);
          socket.send(Buffer.from(reply));
        } else if (bytes[0] === 0xfe && bytes.length > 3) {
          const targetLen = (bytes[1] << 8) | bytes[2];
          const body = bytes.slice(3 + targetLen);
          const peerDid = new TextEncoder().encode('did:plc:bbbbbbbbbbbbbbbbbbbbbbbb');
          const reply = new Uint8Array(3 + peerDid.length + body.length);
          reply[0] = 0xfe;
          reply[1] = (peerDid.length >> 8) & 0xff;
          reply[2] = peerDid.length & 0xff;
          reply.set(peerDid, 3);
          reply.set(body, 3 + peerDid.length);
          socket.send(Buffer.from(reply));
        }
      });
    });

    // Mock Physics WebSocket for PhysicsWorldConnection (/physics/<did>/<rkey>).
    const physicsCommands: Array<Record<string, unknown>> = [];
    await page.routeWebSocket(/\/physics\//, (socket) => {
      let currentScene: Record<string, unknown> | undefined;
      let sceneRev = 0;
      const sendSnapshot = () => {
        socket.send(Buffer.from(JSON.stringify({
          t: 1,
          at: 1000,
          p: [did],
          ...(currentScene ? { s: currentScene, sr: sceneRev } : {}),
          b: { [`player:${did}`]: [1.5, 0.9, -2.0, 0, 0, 0, 1] },
          c: [[`player:${did}`, 'goal', 1]],
        })));
      };
      sendSnapshot();
      socket.onMessage((data) => {
        const text = typeof data === 'string' ? data : new TextDecoder().decode(new Uint8Array(data));
        const msg = JSON.parse(text) as Record<string, unknown>;
        physicsCommands.push(msg);
        if (msg.cmd === 'loadScene') {
          if (msg.scene && typeof msg.scene === 'object') {
            const same = JSON.stringify(currentScene) === JSON.stringify(msg.scene);
            if (msg.reload === true || !same) {
              currentScene = msg.scene as Record<string, unknown>;
              sceneRev++;
              sendSnapshot();
            }
          }
          if (typeof msg.req === 'number') {
            socket.send(Buffer.from(JSON.stringify({ ack: msg.req })));
          }
        }
      });
    });

    // Mock AgentRelay backhaul WebSocket for Design Mode (triggers custom tool + capture_viewport).
    const agentReplies: Array<Record<string, unknown>> = [];
    let registeredToolNames: string[] = [];
    await page.routeWebSocket(/\/agent\/backhaul\//, (socket) => {
      socket.onMessage((data) => {
        const text = typeof data === 'string' ? data : data.toString('utf8');
        const msg = JSON.parse(text) as Record<string, unknown>;
        if (msg.type === 'register') {
          registeredToolNames = (msg.tools as Array<{ name: string }>).map(t => t.name);
          socket.send(Buffer.from(JSON.stringify({ type: 'registered' })));
          socket.send(Buffer.from(JSON.stringify({
            type: 'call', id: 'c1', tool: 'set_piece_mesh', args: { piece: 'knight' },
          })));
          socket.send(Buffer.from(JSON.stringify({
            type: 'call', id: 'c2', tool: 'capture_viewport', args: {},
          })));
          socket.send(Buffer.from(JSON.stringify({
            type: 'call', id: 'sheet', tool: 'animation_storyboard', args: {},
          })));
        } else if (msg.type === 'reply') {
          agentReplies.push(msg);
        }
      });
    });

    await page.route(origin + '/**', async (route) => {
      const url = new URL(route.request().url());
      if (url.pathname === '/') {
        return route.fulfill({ contentType: 'text/html', body: '<!doctype html><canvas id="c" width="64" height="64"></canvas>' });
      }
      if (url.pathname === '/sdk.js') {
        return route.fulfill({ contentType: 'text/javascript', body: script });
      }
      if (url.pathname === '/' + did) {
        return route.fulfill({
          json: {
            id: did,
            service: [{ id: '#atproto_pds', type: 'AtprotoPersonalDataServer', serviceEndpoint: origin }],
          },
        });
      }
      if (url.pathname === '/xrpc/com.atproto.repo.uploadBlob') {
        const bytes = route.request().postDataBuffer() ?? Buffer.alloc(0);
        const mimeType = route.request().headers()['content-type'] ?? 'application/octet-stream';
        return route.fulfill({
          json: {
            blob: {
              $type: 'blob',
              mimeType,
              ref: { $link: rawCid(bytes) },
              size: bytes.length,
            },
          },
        });
      }
      if (url.pathname === '/xrpc/com.atproto.repo.putRecord') {
        const body = route.request().postDataJSON() as {
          repo: string; collection: string; rkey: string; record: Record<string, unknown>;
        };
        const key = `${body.collection}/${body.rkey}`;
        const cid = `cid-${++seq}`;
        const uri = `at://${body.repo}/${body.collection}/${body.rkey}`;
        repo.set(key, { uri, cid, value: body.record });
        return route.fulfill({ json: { uri, cid } });
      }
      if (url.pathname === '/xrpc/com.atproto.repo.getRecord') {
        const col = url.searchParams.get('collection')!;
        const rkey = url.searchParams.get('rkey')!;
        const found = repo.get(`${col}/${rkey}`);
        return found
          ? route.fulfill({ json: found })
          : route.fulfill({ status: 400, json: { error: 'RecordNotFound' } });
      }
      if (url.pathname === '/xrpc/com.atproto.repo.deleteRecord') {
        const body = route.request().postDataJSON() as { collection: string; rkey: string };
        repo.delete(`${body.collection}/${body.rkey}`);
        return route.fulfill({ status: 204, body: '' });
      }
      return route.fulfill({ status: 404 });
    });

    await page.goto(origin);
    const result = await page.evaluate(async ({ did, gameUri }) => {
      const sdk = await import(new URL('/sdk.js', location.href).href) as typeof import('devolve-sdk');
      const {
        BodyControlKind,
        BodyMotion,
        BodyShapeKind,
        ColliderShapeKind,
        CollisionKind,
        Devolve,
        KinematicMotionKind,
        PHYSICS_SCENE_MIME_TYPE,
        PhysicsSceneSourceKind,
        WorldStatus,
        decodePhysicsScene,
        encodePhysicsScene,
      } = sdk;

      const devolve = new Devolve({
        game: gameUri,
        appView: location.origin,
        realtimeOrigin: location.origin,
        playUrl: location.origin + '/g/chess',
        plcDirectory: location.origin,
        async ticketProvider(_hostDid: string, rkey: string) {
          return 'pt_' + rkey;
        },
        async onSignIn(handle: string) {
          return Devolve.authorizedPlayer({
            did,
            handle,
            pdsUrl: location.origin,
            async fetch(url, init) {
              return fetch(url, init);
            },
          });
        },
      });

      const user = await devolve.signIn({ handle: 'alice.example.com' });
      const rampVerts = new Float32Array([
        -2, 0, 0,
        2, 0, 0,
        2, 1, -4,
        -2, 1, -4,
      ]);
      const rampIndices = new Uint32Array([0, 1, 2, 0, 2, 3]);
      const scene: import('devolve-sdk').PhysicsScene = {
        gravity: [0, -9.81, 0],
        customBodies: { maxPerPlayer: 1, maxSpeed: 8.0 },
        prefabs: {
          snowball: {
            shape: { kind: BodyShapeKind.Sphere, radius: 0.15 },
            mass: 0.4,
            maxPerPlayer: 4,
          },
          wood_wall: {
            shape: { kind: BodyShapeKind.Box, halfExtents: [1.5, 1.5, 0.15] },
            motion: BodyMotion.Fixed,
            maxPerPlayer: 6,
          },
        },
        colliders: [
          {
            kind: ColliderShapeKind.Box,
            id: 'floor',
            center: [0, -0.5, 0],
            halfExtents: [30, 0.5, 30],
            friction: 0.0,
            restitution: 0.1,
          },
          {
            kind: ColliderShapeKind.Trimesh,
            id: 'ramp',
            vertices: rampVerts,
            indices: rampIndices,
          },
          {
            kind: ColliderShapeKind.Box,
            id: 'goal',
            center: [0, 1, -20],
            halfExtents: [2, 2, 1],
            collision: CollisionKind.Trigger,
          },
        ],
        kinematics: [
          {
            id: 'pendulum_1',
            shape: { kind: BodyShapeKind.Box, halfExtents: [1.0, 0.4, 0.2] },
            position: [0, 1.5, 0],
            motion: {
              kind: KinematicMotionKind.Pendulum,
              pivot: [0, 5.5, 0],
              axis: [0, 0, 1],
              maxAngle: 1.05,
              period: 3.0,
            },
            restitution: 0.9,
          },
        ],
        bodies: [
          {
            id: 'barrel_1',
            shape: { kind: BodyShapeKind.Capsule, radius: 0.35, height: 1.0 },
            position: [2, 1, -3],
            mass: 12,
            control: { kind: BodyControlKind.Anyone },
          },
        ],
      };
      const dphysBytes = encodePhysicsScene(scene);
      const dphysRoundTrip = decodePhysicsScene(dphysBytes);
      const wallMotion = dphysRoundTrip.prefabs?.wood_wall?.motion;
      const trimeshRoundTrip = dphysRoundTrip.colliders?.find(
        (c): c is import('devolve-sdk').PhysicsStaticTrimesh => c.id === 'ramp',
      );
      if (false) {
        const badCollider: import('devolve-sdk').PhysicsStaticCollider = {
          // @ts-expect-error Static collider kind must be a ColliderShapeKind enum member.
          kind: 'box',
          id: 'bad',
          center: [0, 0, 0],
          halfExtents: [1, 1, 1],
        };
        const badBodyShape: import('devolve-sdk').PhysicsBodyShape = {
          // @ts-expect-error Dynamic body shape kind must be a BodyShapeKind enum member.
          kind: 'sphere',
          radius: 1,
        };
        const badSource: import('devolve-sdk').PhysicsSceneSource = {
          // @ts-expect-error Scene source kind must be a PhysicsSceneSourceKind enum member.
          kind: 'asset',
          path: 'scenes/courtyard.dphys',
        };
        void badCollider;
        void badBodyShape;
        void badSource;
      }
      const uploadedScene = await user.uploadPhysicsScene(scene);
      const world = await user.createWorld({
        label: 'Friday Chess',
        capacity: 4,
        listed: true,
        requireInvite: true,
        lifetimeSeconds: 3600,
        config: { map: 'courtyard', round: 0 },
      });
      const playLink = world.createPlayLink();
      const hasLink = devolve.hasWorldLink(playLink);

      // Pause -> getWorld -> resume without expiry -> owner config update.
      const paused = await user.pauseWorld(world);
      const loaded = await devolve.getWorld(world.uri);
      const resumed = await user.resumeWorld(paused, { clearExpiry: true });
      const configured = await user.updateWorld(resumed, {
        config: { map: 'station', round: 1 },
      });
      const savedConfig = configured.config as Record<string, unknown>;

      // Player Content CAS update + delete.
      await user.updateRecord('com.example.chess.progress', 'main', (curr) => ({
        wins: ((curr?.wins as number | undefined) ?? 0) + 1,
      }));
      const prog = await user.getRecord('com.example.chess.progress', 'main');
      await user.deleteRecord('com.example.chess.progress', 'main');
      const progAfterDelete = await user.getRecord('com.example.chess.progress', 'main');

      // Stateless stock relay WorldConnection via resolveWorldLink + connectRelay.
      const resolvedLink = await devolve.resolveWorldLink(configured.createPlayLink());
      const conn = await user.connectRelay(resolvedLink);
      const receivedEvents: Array<{ senderDid: string; message: unknown; isDirect: boolean }> = [];
      const gotBoth = new Promise<void>((resolve) => {
        conn.onMessage((ev) => {
          receivedEvents.push({
            senderDid: ev.senderDid,
            message: ev.message,
            isDirect: ev.isDirect,
          });
          if (receivedEvents.length === 2) resolve();
        });
      });
      await conn.broadcast({ move: 'e2e4' });
      await conn.sendTo('did:plc:bbbbbbbbbbbbbbbbbbbbbbbb', { sync: 'courtyard' });
      await gotBoth;
      const participants = [...conn.participants];
      await conn.leave();

      // Unified rigid-body PhysicsWorldConnection via connectPhysics.
      const observedScenes: Array<import('devolve-sdk').PhysicsSceneSource> = [];
      const physics = await user.connectPhysics(resolvedLink);
      const sceneBeforeLoad = physics.scene ?? null;
      const offScene = physics.onScene((nextScene) => {
        observedScenes.push(nextScene);
      });
      const courtyardSource: import('devolve-sdk').PhysicsSceneSource = {
        kind: PhysicsSceneSourceKind.Asset,
        path: 'scenes/courtyard.dphys',
      };
      await physics.loadScene(courtyardSource);
      const initialPhysicsScene = physics.scene;
      const bodyId = `player:${user.did}`;
      await physics.addBody({
        id: bodyId,
        shape: { kind: BodyShapeKind.Capsule, radius: 0.35, height: 1.8 },
        position: [0, 1.5, 0],
        mass: 75,
        friction: 0,
        lockRotation: true,
        maxSpeed: 8.0,
      });
      await physics.spawnPrefab('snowball', {
        id: 'sb1',
        position: [0, 2, -1],
        impulse: [0, 2, -12],
      });
      await physics.spawnPrefab('wood_wall', {
        id: 'wall1',
        position: [3, 1.5, 0],
        rotation: [0, 0.70710678, 0, 0.70710678],
      });
      await physics.setForce(bodyId, [900, 0, -400]);
      await physics.applyImpulse(bodyId, [0, 320, 0]);
      await physics.loadScene(uploadedScene);
      await physics.loadScene(uploadedScene);
      offScene();
      let replayedScene: import('devolve-sdk').PhysicsSceneSource | null = null;
      const offReplay = physics.onScene((s) => {
        replayedScene = s;
      });
      await new Promise((r) => setTimeout(r, 0));
      offReplay();
      const updatedPhysicsScene = physics.scene;
      const sampled = physics.sampleBodies();
      const physicsParticipants = [...physics.participants];
      await physics.leave();

      // Design Mode with real <canvas> capture_viewport!
      const canvas = document.getElementById('c') as HTMLCanvasElement;
      const ctx = canvas.getContext('2d')!;
      let rendered = 0;
      let entered = 0;
      let exited = 0;
      devolve.registerDesignMode({
        label: 'Craft Chess Pieces',
        canvas,
        render: () => {
          rendered++;
          ctx.fillStyle = '#3366ff';
          ctx.fillRect(0, 0, 64, 64);
        },
        onEnter: () => { entered++; },
        onExit: () => { exited++; },
        tools: {
          animation_storyboard: {
            description: 'Capture one contact sheet.',
            handler: async () => ({
              kind: 'devolve.design.png', metadata: {times: [0]},
              bytes: Uint8Array.from(atob(canvas.toDataURL().split(',')[1]), ch=>ch.charCodeAt(0)),
            }),
          },
          set_piece_mesh: {
            description: 'Replace one piece mesh.',
            handler: (args) => ({ ok: true, piece: args.piece }),
          },
        },
      });
      const pairing = await devolve.enterDesignMode();
      await new Promise((r) => setTimeout(r, 150));
      await devolve.exitDesignMode();

      await user.deleteWorld(resumed);
      const deletedWorld = await devolve.getWorld(world.uri);

      return {
        publisherDid: devolve.publisherDid,
        userDid: user.did,
        userHandle: user.handle,
        isGuest: user.isGuest,
        hasLink,
        pausedStatus: loaded?.status === WorldStatus.Paused,
        resumedStatus: resumed.status === WorldStatus.Active && resumed.expiresAt === null,
        savedConfig,
        dphysMagic: String.fromCharCode(...dphysBytes.slice(0, 4)),
        dphysMime: PHYSICS_SCENE_MIME_TYPE,
        wallMotionIsFixed: wallMotion === BodyMotion.Fixed,
        pendulumId: dphysRoundTrip.kinematics?.[0]?.id,
        floorFriction: dphysRoundTrip.colliders?.[0]?.friction,
        trimeshVertsIsF32: trimeshRoundTrip?.vertices instanceof Float32Array,
        trimeshIndicesIsU32: trimeshRoundTrip?.indices instanceof Uint32Array,
        trimeshVertCount: trimeshRoundTrip?.vertices.length,
        uploadedScene,
        sceneBeforeLoad,
        initialPhysicsScene,
        updatedPhysicsScene,
        observedScenes,
        replayedScene,
        recordKeyLen: configured.recordKey.length,
        wins: prog?.value.wins,
        progDeleted: progAfterDelete === null,
        receivedEvents,
        participants,
        physicsParticipants,
        sampledPlayerPos: sampled[bodyId]?.position,
        pairingEndpoint: pairing.endpoint,
        rendered,
        entered,
        exited,
        deletedWorld: deletedWorld === null,
      };
    }, { did, gameUri });

    assert.equal(result.publisherDid, pubDid);
    assert.equal(result.userDid, did);
    assert.equal(result.userHandle, 'alice.example.com');
    assert.equal(result.isGuest, false);
    assert.equal(result.hasLink, true);
    assert.equal(result.pausedStatus, true);
    assert.equal(result.resumedStatus, true);
    assert.deepEqual(result.savedConfig, {
      map: 'station',
      round: 1,
    });
    assert.equal(result.dphysMagic, 'DPHY');
    assert.equal(result.dphysMime, 'application/vnd.devolve.physics');
    assert.equal(result.wallMotionIsFixed, true);
    assert.equal(result.pendulumId, 'pendulum_1');
    assert.equal(result.floorFriction, 0);
    assert.equal(result.trimeshVertsIsF32, true);
    assert.equal(result.trimeshIndicesIsU32, true);
    assert.equal(result.trimeshVertCount, 12);
    assert.equal(result.uploadedScene.kind, 'blob');
    assert.equal(result.uploadedScene.did, did);
    assert.equal(result.uploadedScene.cid.length, 59);
    assert.equal(result.sceneBeforeLoad, null);
    assert.deepEqual(result.initialPhysicsScene, {
      kind: 'asset',
      path: 'scenes/courtyard.dphys',
    });
    assert.deepEqual(result.updatedPhysicsScene, result.uploadedScene);
    assert.deepEqual(result.observedScenes, [
      { kind: 'asset', path: 'scenes/courtyard.dphys' },
      result.uploadedScene,
    ]);
    assert.deepEqual(result.replayedScene, result.uploadedScene);
    assert.equal(result.recordKeyLen, 64);
    assert.equal(result.wins, 1);
    assert.equal(result.progDeleted, true);
    assert.deepEqual(result.participants, [
      did,
      'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb',
    ]);
    assert.deepEqual(result.physicsParticipants, [did]);
    assert.deepEqual(result.sampledPlayerPos, [1.5, 0.9, -2]);
    assert.deepEqual(
      physicsCommands.map((c) => c.cmd),
      ['loadScene', 'addBody', 'spawnPrefab', 'spawnPrefab', 'setForce', 'applyImpulse', 'loadScene', 'loadScene'],
    );
    assert.equal(physicsCommands[1]?.lockRotation, true);
    assert.equal(physicsCommands[2]?.prefab, 'snowball');
    assert.equal(physicsCommands[3]?.prefab, 'wood_wall');
    assert.ok(Array.isArray(physicsCommands[3]?.rotation));
    assert.deepEqual(physicsCommands[4]?.force, [900, 0, -400]);
    assert.deepEqual(result.receivedEvents, [
      {
        senderDid: 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb',
        message: { move: 'e2e4' },
        isDirect: false,
      },
      {
        senderDid: 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb',
        message: { sync: 'courtyard' },
        isDirect: true,
      },
    ]);
    assert.match(result.pairingEndpoint, /^https:\/\/play\.example\.com\/agent\/mcp\//);
    assert.equal(result.entered, 1);
    assert.equal(result.exited, 1);
    assert.equal(result.rendered, 1);
    assert.equal(result.deletedWorld, true);

    assert.deepEqual(registeredToolNames, ['animation_storyboard', 'set_piece_mesh', 'capture_viewport']);
    const sheet = agentReplies.find(r=>r.id==='sheet')?.content as Array<Record<string,unknown>>;
    assert.deepEqual(JSON.parse(sheet[0].text as string),{times:[0]});
    assert.equal(sheet[1].type,'image');
    assert.equal(sheet[1].mimeType,'image/png');
    assert.match(sheet[1].data as string,/^iVBOR/);
    const c1 = agentReplies.find(r => r.id === 'c1');
    const c2 = agentReplies.find(r => r.id === 'c2');
    assert.equal(c1?.ok, true);
    assert.equal(c2?.ok, true);
    const pngItem = (c2?.content as Array<Record<string, unknown>>)?.[0];
    assert.equal(pngItem?.type, 'image');
    assert.equal(pngItem?.mimeType, 'image/png');
    assert.equal(typeof pngItem?.data, 'string');
    assert.ok((pngItem?.data as string).length > 50);
  } finally {
    await browser.close();
  }
});

test('built-in browser OAuth links a guest before cleanup and mints permanent play tickets', { timeout: 30_000 }, async () => {
  const browser = await chromium.launch({ channel: process.env.CHROME_CHANNEL ?? 'chrome' });
  try {
    const context = await browser.newContext();
    const page = await context.newPage();
    const game = 'https://game.example';
    const appView = 'https://appview.example';
    const pds = 'https://pds.example';
    const did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
    const guestDid = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
    const gameUri = 'at://' + did + '/gg.devolve.game.catalog/3k2a222222223';
    const collection = 'com.example.chess.progress';
    const calls: string[] = [];
    const revoked: string[] = [];
    let challenge: string;
    let world: object;
    const flow = 'a'.repeat(24);
    const callbackCode = 'b'.repeat(43);
    const script = readFileSync(new URL('../build/index.js', import.meta.url), 'utf8');
    const cors = {
      'Access-Control-Allow-Origin': '*',
      'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
      'Access-Control-Allow-Headers': 'Authorization, Content-Type, X-Devolve-Player-Code',
    };
    await context.route('**/*', async route => {
      const request = route.request();
      const url = new URL(request.url());
      const json = (value: object) => route.fulfill({ headers: cors, json: value });
      if (request.method() === 'OPTIONS') return route.fulfill({ headers: cors, status: 204 });
      switch (url.pathname) {
        case '/':
          return route.fulfill({ contentType: 'text/html', headers: {
            'Cross-Origin-Opener-Policy': 'same-origin',
            'Cross-Origin-Embedder-Policy': 'require-corp',
          }, body: `<!doctype html><button>Upgrade account</button><script type="module">
            import {Devolve} from '/sdk.js';
            const callback = location.hash.startsWith('#devolveOAuth=');
            const sdk = new Devolve({game: '${gameUri}', appView: '${appView}',
              realtimeOrigin: location.origin, plcDirectory: '${pds}', serverSideOAuth: true});
            if (!callback) {
              const guest = await sdk.signInAsGuest();
              const button = document.querySelector('button');
              button.onclick = async () => {
                try {
                  const user = await guest.linkAccount({handle: 'alice.example', migrateCollections: ['${collection}']});
                  const world = await user.createWorld({capacity: 2});
                  const socket = await user.connectWasm(world);
                  await socket.close();
                  const active = (await sdk.currentUser()).did;
                  await sdk.signOut({clearGuest: true});
                  if (await sdk.currentUser()) throw new Error('Player survived logout');
                  button.textContent = active;
                } catch (error) {
                  button.textContent = String(error);
                }
              };
              button.dataset.ready = 'true';
            }
          </script>` });
        case '/sdk.js':
          return route.fulfill({ contentType: 'text/javascript', body: script });
        case '/ident/device-account':
          return json({ did: guestDid, handle: 'guest.example', session: 'gs_guest',
            pdsUrl: pds, accessJwt: 'guest-jwt', sessionExpiresAt: new Date(Date.now() + 60000).toISOString() });
        case '/ident/nonce':
          assert.equal(url.searchParams.get('did'), guestDid);
          return json({ nonce: 'link-nonce' });
        case '/auth/player/start':
          assert.equal(url.searchParams.get('handle'), 'alice.example');
          assert.equal(url.searchParams.get('game'), gameUri);
          assert.equal(url.searchParams.get('return'), game + '/');
          challenge = url.searchParams.get('handoff')!;
          return json({ flow, authorizationUrl: appView + '/auth/continue?flow=' + flow, expiresInMs: 10000 });
        case '/auth/continue':
          return route.fulfill({ status: 302, headers: {
            'Location': game + '/#devolveOAuth=' + flow + '.' + callbackCode,
          } });
        case '/auth/result':
          assert.equal(request.headers()['x-devolve-player-code'], callbackCode);
          assert.equal(createHash('sha256').update(request.headers().authorization.slice(7)).digest('hex'), challenge);
          return json({ status: 'ok', did, handle: 'alice.example', pds, session: 'gs_permanent' });
        case '/xrpc/com.atproto.repo.listRecords':
          return json({ records: [{ uri: `at://${guestDid}/${collection}/main`, value: { moves: 1 } }] });
        case '/auth/player/repo/com.atproto.repo.putRecord': {
          assert.equal(request.headers().authorization, 'Bearer gs_permanent');
          const { repo, collection: nsid, rkey, record } = request.postDataJSON();
          assert.equal(repo, did);
          if (nsid === collection) calls.push('copy');
          else world = { value: record, uri: `at://${did}/${nsid}/${rkey}`, cid: 'saved' };
          return json({ uri: `at://${did}/${nsid}/${rkey}`, cid: 'saved' });
        }
        case '/ident/logout':
          assert.equal(request.method(), 'POST');
          revoked.push(request.headers().authorization);
          return json({ ok: true });
        case '/ident/link': {
          assert.equal(request.headers().authorization, 'Bearer gs_permanent');
          const proof = request.postDataJSON();
          assert.equal(proof.guestDid, guestDid);
          assert.equal(proof.permanentDid, did);
          assert.equal(proof.nonce, 'link-nonce');
          assert.equal(JSON.parse(Buffer.from(proof.assertion.split('.')[1], 'base64url').toString()).purpose, 'link');
          calls.push('link');
          return json({ status: 'ok', guestDid, blueskyDid: did });
        }
        case '/xrpc/com.atproto.repo.deleteRecord':
          assert.equal(request.headers().authorization, 'Bearer guest-jwt');
          calls.push('delete');
          return route.fulfill({ status: 204, headers: cors });
        case '/xrpc/com.atproto.repo.getRecord':
          return json(world);
        case '/' + did:
          return json({ id: did, service: [{ id: '#atproto_pds', type: 'AtprotoPersonalDataServer', serviceEndpoint: pds }] });
        case '/ident/play-ticket':
          assert.equal(request.headers().authorization, 'Bearer gs_permanent');
          assert.equal(request.postDataJSON().hostDid, did);
          calls.push('ticket');
          return json({ ticket: 'permanent' });
      }
      if (url.pathname.endsWith('/release.json')) {
        return json({ services: ['stateless-worker', 'stateful-worker'],
          worker: { module: 'game.wasm', world: { capacity: 4, callers: ['guest', 'authenticated'], tickHz: 30 } },
          files: [{ path: 'game.wasm', blob: { ref: { $link: rawCid(new Uint8Array([1])) } } }],
        });
      }
      return route.fulfill({ status: 404, headers: cors });
    });
    await page.routeWebSocket(/\/wasm\//, socket => {
      assert.equal(new URL(socket.url()).searchParams.get('ticket'), 'permanent');
    });
    await page.goto(game);
    const button = page.locator('button[data-ready]');
    await button.click();
    await page.waitForFunction(expected => document.querySelector('button')?.textContent === expected, did, { timeout: 15000 })
      .catch(async error => { throw new Error(await button.textContent() ?? 'No sign-in result', { cause: error }); });
    assert.deepEqual(calls, ['copy', 'link', 'delete', 'ticket']);
    assert.deepEqual(revoked.sort(), ['Bearer gs_guest', 'Bearer gs_permanent']);
  } finally {
    await browser.close();
  }
});

const cdnPublic = new URL('../../../apps/game_cdn/public/', import.meta.url);

test('the CDN Design Mode dock pairs the iframe and the SDK uses hosted settings', {
  timeout: 30000,
  skip: !['player.js', 'player-frame.js'].every(path => existsSync(new URL(path, cdnPublic))),
}, async () => {
  const appView = 'https://appview.example.test';
  const relay = 'https://relay.example.test';
  const did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
  const rkey = '3k2a222222223';
  const game = 'at://' + did + '/gg.devolve.game.catalog/' + rkey;
  const sdk = readFileSync(new URL('../build/index.js', import.meta.url));
  const server = createServer((request, response) => {
    const path = new URL(request.url!, 'http://localhost').pathname;
    const send = (type: string, body: string | Buffer) => {
      response.writeHead(200, { 'Content-Type': type, 'Access-Control-Allow-Origin': '*' });
      response.end(body);
    };
    if (path === '/game/') {
      return send('text/html', '<!doctype html><script src="/player.js" defer></script>' +
        '<main data-scope="fixture" data-frame-script="/player-frame.js" data-entry="/entry" data-assets="/" data-appview="' + appView +
        '" data-realtime-origin="' + relay + '">' +
        '<details id="design-mode" hidden><summary>Craft with Agent</summary>' +
        '<button id="design-enter">Enter Design Mode</button><div id="design-pairing" hidden>' +
        '<textarea readonly></textarea><button id="design-copy">Copy MCP command</button>' +
        '<button id="design-exit">Disconnect</button></div><output role="status"></output></details>' +
        '<iframe sandbox="allow-scripts"></iframe><output></output></main>');
    }
    if (path === '/entry') {
      return send('text/html', '<canvas width="16" height="16"></canvas><output id="checks"></output>' +
        '<button id="clear">Clear invite hash</button><script type="module" src="/game.js"></script>');
    }
    if (path === '/game.js') {
      return send('text/javascript', [
        "import { Devolve } from '/sdk.js';",
        "const client = new Devolve({game: '" + game + "'});",
        "const output = document.querySelector('#checks');",
        "client.registerDesignMode({label: 'Fixture', canvas: document.querySelector('canvas'),",
        "  onEnter: () => document.body.dataset.design = 'active',",
        "  onExit: () => document.body.dataset.design = 'inactive'});",
        "document.querySelector('#clear').onclick = () => window.devolve.setHash('');",
        "window.addEventListener('devolve-hash', () => document.body.dataset.url = window.devolve.url);",
        "const guest = await client.signInAsGuest({challengeToken: 'fixture-challenge'});",
        "output.textContent = JSON.stringify([location.href, client.hasWorldLink(location.href),",
        "  await client.game.authorityDid, guest.did]);",
      ].join('\n'));
    }
    if (path === '/sdk.js') return send('text/javascript', sdk);
    if (path === '/player.js' || path === '/player-frame.js') {
      return send('text/javascript', readFileSync(new URL(path.slice(1), cdnPublic)));
    }
    response.writeHead(404).end();
  });
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve));
  const origin = 'http://127.0.0.1:' + (server.address() as { port: number }).port;
  const browser = await chromium.launch({ channel: process.env.CHROME_CHANNEL ?? 'chrome' });
  try {
    const context = await browser.newContext();
    await context.grantPermissions(['clipboard-read', 'clipboard-write'], { origin });
    const page = await context.newPage();
    page.setDefaultTimeout(5000);
    const pageErrors: string[] = [];
    page.on('pageerror', error => pageErrors.push(error.message));
    const cors = {
      'Access-Control-Allow-Origin': '*',
      'Access-Control-Allow-Headers': 'Content-Type',
      'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
    };
    await page.route(appView + '/**', async route => {
      const request = route.request();
      if (request.method() === 'OPTIONS') return route.fulfill({ status: 204, headers: cors });
      switch (decodeURIComponent(new URL(request.url()).pathname)) {
        case '/ident/device-account':
          assert.equal(request.postDataJSON().challengeToken, 'fixture-challenge');
          return route.fulfill({ headers: cors, json: { did, handle: 'guest.example.test',
            session: 'gs_fixture', sessionExpiresAt: new Date(Date.now() + 60_000).toISOString() } });
        case '/v1/games/' + did + '/' + rkey:
          return route.fulfill({ headers: cors, json: { game: { uri: game, authorityDid: did } } });
        default:
          return route.fulfill({ status: 404, headers: cors });
      }
    });
    let resolveCapture: (reply: Record<string, unknown>) => void;
    const capture = new Promise<Record<string, unknown>>(resolve => { resolveCapture = resolve; });
    let resolveClose: () => void;
    const closed = new Promise<void>(resolve => { resolveClose = resolve; });
    await page.routeWebSocket(/^wss:\/\/relay\.example\.test\/agent\/backhaul\//, socket => {
      socket.onMessage(bytes => {
        const message = JSON.parse(bytes.toString());
        if (message.type === 'register') {
          assert(message.tools.some((tool: { name: string }) => tool.name === 'capture_viewport'));
          socket.send(Buffer.from(JSON.stringify({ type: 'registered' })));
          socket.send(Buffer.from(JSON.stringify({
            type: 'call', id: 'capture', tool: 'capture_viewport', args: {},
          })));
        }
        if (message.type === 'reply') resolveCapture(message);
      });
      socket.onClose(() => resolveClose());
    });

    const invite = new URL('/game/', origin);
    invite.searchParams.set('world', did + '/' + rkey);
    invite.hash = 'invite=' + 'a'.repeat(43);
    await page.goto(invite.href);
    const iframe = page.frameLocator('iframe');
    const ready = iframe.locator('#checks');
    await iframe.getByText(JSON.stringify(['about:srcdoc', true, did, did]), { exact: true }).waitFor()
      .catch(async error => {
        throw new Error('Hosted checks: ' + await ready.textContent() +
          ' | ' + pageErrors.join(' | '), { cause: error });
      });
    assert.equal(await ready.textContent(), JSON.stringify(['about:srcdoc', true, did, did]));
    const vault = await page.evaluate(async () => {
      const db = await new Promise<IDBDatabase>((resolve, reject) => {
        const open = indexedDB.open('devolve-dart-guest-vault', 1);
        open.onsuccess = () => resolve(open.result);
        open.onerror = () => reject(open.error);
      });
      try {
        const entries = await new Promise<unknown[]>((resolve, reject) => {
          const request = db.transaction('vault').objectStore('vault').getAll();
          request.onsuccess = () => resolve(request.result);
          request.onerror = () => reject(request.error);
        });
        return {
          nonExtractable: entries.some(entry => entry instanceof CryptoKey && !entry.extractable),
          encryptedAccount: entries.some(entry => typeof entry === 'string' &&
            Object.hasOwn(JSON.parse(entry), 'data') && !entry.includes('recoveryKey')),
        };
      } finally {
        db.close();
      }
    });
    assert.deepEqual(vault, { nonExtractable: true, encryptedAccount: true });
    await page.getByText('Craft with Agent').click();
    await page.getByRole('button', { name: 'Enter Design Mode' }).click();
    const reply = await capture;
    assert.equal(reply.id, 'capture');
    assert.match(JSON.stringify(reply), /image\/png/);
    assert.equal(await iframe.locator('body').getAttribute('data-design'), 'active');
    await page.getByRole('button', { name: 'Copy MCP command' }).click();
    await page.getByText('Copied.', { exact: true }).waitFor();
    const command = await page.evaluate(() => navigator.clipboard.readText());
    assert.match(command, /https:\/\/relay\.example\.test\/agent\/mcp\/[a-f0-9]{64}/);
    await page.getByRole('button', { name: 'Disconnect' }).click();
    await closed;
    await page.getByText('Disconnected.', { exact: true }).waitFor();
    assert.equal(await iframe.locator('body').getAttribute('data-design'), 'inactive');
    await iframe.getByRole('button', { name: 'Clear invite hash' }).click();
    await iframe.locator('body[data-url]:not([data-url*="#invite"])').waitFor();
    await page.goBack();
    await iframe.locator('body[data-url*="#invite"]').waitFor();
    assert.equal(await iframe.locator('body').getAttribute('data-url'), invite.href);
  } finally {
    await browser.close();
    await new Promise<void>(resolve => server.close(() => resolve()));
  }
});

for (const hosted of [false, true]) {
  test('browser public player OAuth keeps DPoP repository writes at the PDS ' + (hosted ? '(Game CDN)' : '(external)'), {
    timeout: 30000,
    skip: hosted && !['player.js', 'player-frame.js'].every(path => existsSync(new URL(path, cdnPublic))),
  }, async () => {
    const browser = await chromium.launch({ channel: process.env.CHROME_CHANNEL ?? 'chrome' });
    try {
      const context = await browser.newContext();
      const game = 'https://play.example.test';
      const pds = 'https://pds.example.test';
      const issuer = 'https://oauth.example.test';
      const appView = 'https://appview.example.test';
      const issuerDid = 'did:web:appview.example.test';
      const serviceAudience = issuerDid + '#devolve';
      const did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
      const guest = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
      const collection = 'com.example.game.progress';
      const scope = `atproto repo:gg.devolve.world repo:${collection} blob:*/* rpc:gg.devolve.auth.createSession?aud=${issuerDid}%23devolve`;
      const gameUri = `at://${did}/gg.devolve.game.catalog/3k2a222222223`;
      const records = new Map<string, object>();
      const seen: string[] = [];
      let par: URLSearchParams;
      let key: { x: string; y: string };
      const script = readFileSync(new URL('../build/index.js', import.meta.url), 'utf8');
      const oauthClient = game + '/oauth-client.json';
      if (hosted) {
        // The real shell, OAuth metadata and launch page share an HTTPS origin.
        // Chrome loads srcdoc subresources outside the test routing layer.
        // Use the actual packed assets without relying on external DNS.
        const asset = (js: string | Buffer) =>
          'data:text/javascript;base64,' + Buffer.from(js).toString('base64');
        const frame = asset(readFileSync(new URL('player-frame.js', cdnPublic)));
        await context.route(url => url.origin === game, async route => {
          const path = new URL(route.request().url()).pathname;
          const send = (contentType: string, body: string) =>
            route.fulfill({ contentType, headers: { 'Access-Control-Allow-Origin': '*',
              ...(contentType === 'text/html' ? {
                'Cross-Origin-Opener-Policy': 'same-origin',
                'Cross-Origin-Embedder-Policy': 'require-corp',
              } : {}) }, body });
          if (path === '/' || path === '/oauth/callback') {
            const shell = `<main data-scope="fixture" data-frame-script="${frame}" data-entry="${game}/entry" data-assets="${game}/files/"
              data-appview="${appView}" data-realtime-origin="${game}" data-oauth-client="${oauthClient}">
              <iframe sandbox="allow-scripts allow-pointer-lock"></iframe><output></output></main>`;
            return send('text/html', '<!doctype html><script src="/player.js" defer></script>' + (path === '/' ? shell : ''));
          }
          if (path === '/entry') {
            const app = asset(`
              import { Devolve } from '${asset(script)}';
              const sdk = new Devolve({game: '${gameUri}', playUrl: '${game}/'});
              const button = document.querySelector('button');
              button.onclick = async () => {
                try {
                  const user = await sdk.signIn({handle: 'alice.example.test'});
                  await user.uploadBlob(new Uint8Array([4, 2]), 'application/octet-stream');
                  await user.setRecord('${collection}', 'progress', {moves: 1});
                  await user.updateRecord('${collection}', 'progress', value => ({moves: value.moves + 1}));
                  await user.deleteRecord('${collection}', 'progress');
                  button.textContent = user.did + ' complete';
                } catch (error) { button.textContent = String(error); }
              };
              button.dataset.ready = 'true';
            `);
            return send('text/html', `<button>Sign in</button><script type="module" src="${app}"></script>`);
          }
          if (path === '/player.js') {
            return send('text/javascript', readFileSync(new URL(path.slice(1), cdnPublic), 'utf8'));
          }
          return route.fulfill({ status: 404 });
        });
      }
      const cors = {
        'Access-Control-Allow-Origin': '*',
        'Access-Control-Allow-Headers': 'DPoP, Authorization, Content-Type',
        'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
        'Access-Control-Expose-Headers': 'DPoP-Nonce',
      };
      function proof(encoded: string, method: string, url: URL) {
        const [header, body, signature] = encoded.split('.');
        const { jwk, alg, typ } = JSON.parse(Buffer.from(header, 'base64url').toString());
        assert.equal(alg, 'ES256');
        assert.equal(typ, 'dpop+jwt');
        assert.equal(jwk.d, undefined);
        if (key) assert.deepEqual(jwk, key);
        key = jwk;
        assert(verify('sha256', Buffer.from(header + '.' + body), {
          key: createPublicKey({ key: jwk, format: 'jwk' }), dsaEncoding: 'ieee-p1363',
        }, Buffer.from(signature, 'base64url')));
        const claims = JSON.parse(Buffer.from(body, 'base64url').toString());
        assert.equal(claims.htm, method);
        assert.equal(claims.htu, url.origin + url.pathname);
        assert(claims.jti);
        return claims;
      }
      await context.route(url => !hosted || url.origin !== game || url.href === oauthClient, async route => {
        const request = route.request();
        const url = new URL(request.url());
        const method = request.method();
        const headers = request.headers();
        const json = (value: object, status = 200, extra = {}) =>
          route.fulfill({ status, headers: { ...cors, ...extra }, json: value });
        if (method === 'OPTIONS') return route.fulfill({ status: 204, headers: cors });
        if (url.href === oauthClient) {
          return json({ client_id: url.href, client_name: 'Fixture game',
            redirect_uris: [game + '/oauth/callback'], token_endpoint_auth_method: 'none',
            dpop_bound_access_tokens: true, scope });
        }
        if (url.origin === game) {
          switch (url.pathname) {
            case '/':
              return route.fulfill({ contentType: 'text/html', headers: {
                'Cross-Origin-Opener-Policy': 'same-origin',
                'Cross-Origin-Embedder-Policy': 'require-corp',
              }, body: `<!doctype html><button>Upgrade</button><script type="module">
                import { Devolve } from '/sdk.js';
                const sdk = new Devolve({game: '${gameUri}', appView: '${appView}',
                  oauthClientId: location.origin + '/oauth-client.json', plcDirectory: '${pds}'});
                const guest = await sdk.signInAsGuest();
                const button = document.querySelector('button');
                button.onclick = async () => {
                  try {
                    const user = await guest.linkAccount({handle: 'alice.example.test', migrateCollections: ['${collection}']});
                    await user.uploadBlob(new Uint8Array([4, 2]), 'application/octet-stream');
                    await user.setRecord('${collection}', 'progress', {moves: 1});
                    await user.updateRecord('${collection}', 'progress', value => ({moves: value.moves + 1}));
                    await user.deleteRecord('${collection}', 'progress');
                    button.textContent = user.did + ' complete';
                  } catch (error) { button.textContent = String(error); }
                };
                button.dataset.ready = 'true';
              </script>` });
            case '/sdk.js':
              return route.fulfill({ contentType: 'text/javascript', body: script });
            case '/oauth/callback':
              return route.fulfill({ contentType: 'text/html',
                headers: { 'Cross-Origin-Opener-Policy': 'same-origin' },
                body: `<script type="module">import {completePlayerOAuthCallback} from '/sdk.js'; completePlayerOAuthCallback();</script>` });
          }
        }
        if (url.origin === appView) {
          switch (url.pathname) {
            case '/ident/device-account':
              return json({ did: guest, handle: 'guest.example.test', session: 'gs_guest',
                pdsUrl: pds, accessJwt: 'guest-token', sessionExpiresAt: new Date(Date.now() + 60000).toISOString() });
            case '/ident/service-auth':
              assert.equal(headers.authorization, 'Bearer fixture.service.jwt');
              seen.push('session');
              return json({ did, session: 'gs_permanent' });
            case '/ident/nonce':
              return json({ nonce: 'link-nonce' });
            case '/ident/link': {
              assert.equal(headers.authorization, 'Bearer gs_permanent');
              assert.equal(request.postDataJSON().permanentDid, did);
              seen.push('link');
              return json({ status: 'ok', blueskyDid: did, guestDid: guest });
            }
            default:
              assert.fail('Unexpected AppView endpoint ' + url.pathname);
          }
        }
        if (url.pathname === '/xrpc/com.atproto.identity.resolveHandle') return json({ did });
        if (url.pathname === '/' + did) {
          return json({ id: did, alsoKnownAs: ['at://alice.example.test'],
            service: [{ id: '#atproto_pds', type: 'AtprotoPersonalDataServer', serviceEndpoint: pds }] });
        }
        if (url.origin === issuer) {
          switch (url.pathname) {
            case '/.well-known/oauth-authorization-server':
              return json({ issuer, authorization_endpoint: issuer + '/authorize',
                pushed_authorization_request_endpoint: issuer + '/par', token_endpoint: issuer + '/token' });
            case '/par': {
              const claims = proof(headers.dpop, method, url);
              if (claims.nonce !== 'par-nonce') return json({ error: 'use_dpop_nonce' }, 400, { 'DPoP-Nonce': 'par-nonce' });
              par = new URLSearchParams(request.postData()!);
              assert.equal(par.get('scope'), scope);
              assert.equal(par.get('code_challenge_method'), 'S256');
              return json({ request_uri: 'urn:fixture:par', expires_in: 120 }, 201);
            }
            case '/authorize': {
              const target = new URL(par.get('redirect_uri')!);
              target.search = new URLSearchParams({ state: par.get('state')!, iss: issuer, code: 'approved' }).toString();
              return route.fulfill({ status: 302, headers: { Location: target.href } });
            }
            case '/token': {
              proof(headers.dpop, method, url);
              const body = new URLSearchParams(request.postData()!);
              const refresh = body.get('grant_type') === 'refresh_token';
              if (refresh) {
                assert.equal(body.get('refresh_token'), 'refresh-1');
                seen.push('refresh');
              } else {
                assert.equal(body.get('code'), 'approved');
                assert.equal(createHash('sha256').update(body.get('code_verifier')!).digest('base64url'), par.get('code_challenge'));
              }
              return json({ access_token: refresh ? 'access-2' : 'access-1',
                refresh_token: refresh ? 'refresh-2' : 'refresh-1', expires_in: refresh ? 300 : 1,
                scope, sub: did, token_type: 'DPoP' });
            }
          }
        }
        if (url.origin === pds) {
          const operation = url.pathname.split('.').at(-1);
          if (url.pathname === '/.well-known/oauth-protected-resource') return json({ resource: pds, authorization_servers: [issuer] });
          if (headers.authorization === 'Bearer guest-token') {
            if (operation === 'listRecords') return json({ records: [{ uri: `at://${guest}/${collection}/saved`, value: {moves: 4} }] });
            if (operation === 'deleteRecord') {
              seen.push('delete-guest');
              return route.fulfill({ status: 204, headers: cors });
            }
          }
          const claims = proof(headers.dpop, method, url);
          assert.equal(headers.authorization, 'DPoP access-2');
          assert.equal(claims.ath, createHash('sha256').update('access-2').digest('base64url'));
          if (claims.nonce !== 'pds-nonce') return json({ error: 'use_dpop_nonce' }, 401, { 'DPoP-Nonce': 'pds-nonce' });
          if (operation === 'getServiceAuth') {
            assert.equal(url.searchParams.get('aud'), serviceAudience);
            assert.equal(url.searchParams.get('lxm'), 'gg.devolve.auth.createSession');
            seen.push('service-proof');
            return json({ token: 'fixture.service.jwt' });
          }
          if (operation === 'uploadBlob') {
            const bytes = request.postDataBuffer()!;
            seen.push('blob');
            return json({ blob: { $type: 'blob', mimeType: 'application/octet-stream', size: bytes.length,
              ref: { $link: rawCid(bytes) } } });
          }
          if (operation === 'putRecord') {
            const data = request.postDataJSON();
            assert.equal(data.repo, did);
            records.set(data.rkey, data.record);
            seen.push('record:' + data.rkey);
            return json({ uri: `at://${did}/${collection}/${data.rkey}`, cid: 'saved' });
          }
          if (operation === 'getRecord') {
            const key = url.searchParams.get('rkey')!;
            return json({ uri: `at://${did}/${collection}/${key}`, value: records.get(key), cid: 'saved' });
          }
          if (operation === 'deleteRecord') {
            const data = request.postDataJSON();
            assert.equal((records.get(data.rkey) as { moves: number }).moves, 2);
            records.delete(data.rkey);
            seen.push('delete');
            return route.fulfill({ status: 204, headers: cors });
          }
        }
        return route.fulfill({ status: 404, headers: cors });
      });
      const page = await context.newPage();
      await page.goto(game);
      const gamePage = hosted ? page.frameLocator('iframe') : page;
      const button = gamePage.locator('button[data-ready]');
      await button.click();
      await gamePage.getByText(did + ' complete', { exact: true }).waitFor({ timeout: 10000 })
        .catch(async error => { throw new Error(await button.textContent() ?? 'OAuth did not complete', { cause: error }); });
      const keyIsNonExtractable = await page.evaluate(async () => {
        const db = await new Promise<IDBDatabase>((resolve, reject) => {
          const request = indexedDB.open('devolve-player-oauth', 1);
          request.onsuccess = () => resolve(request.result);
          request.onerror = () => reject(request.error);
        });
        try {
          const keys = await new Promise<CryptoKey[]>((resolve, reject) => {
            const request = db.transaction('keys').objectStore('keys').getAll();
            request.onsuccess = () => resolve(request.result);
            request.onerror = () => reject(request.error);
          });
          return keys.length === 1 && !keys[0].extractable;
        } finally {
          db.close();
        }
      });
      assert(keyIsNonExtractable);
      assert.deepEqual(seen, ['refresh', 'service-proof', 'session',
        ...(hosted ? [] : ['record:saved', 'link', 'delete-guest']),
        'blob', 'record:progress', 'record:progress', 'delete']);
    } finally {
      await browser.close();
    }
  });
}

test('Animation workshop edits, public record recovery and rollback in Chrome', async () => {
  const browser = await chromium.launch({ channel: process.env.CHROME_CHANNEL ?? 'chrome' });
  try {
    const page = await browser.newPage();
    await page.route('http://127.0.0.1:8088/**', (route) => {
      const path = new URL(route.request().url()).pathname;
      if (path === '/') return route.fulfill({ contentType: 'text/html', body: '<title>Rehearsal</title>' });
      if (!['/index.js', '/animation.js', '/spec/launch-strike.json'].includes(path))
        return route.abort();
      return route.fulfill({
        contentType: path.endsWith('.js') ? 'text/javascript' : 'application/json',
        body: readFileSync(new URL('../build' + path, import.meta.url)),
      });
    });
    await page.goto('http://127.0.0.1:8088/');
    const result = await page.evaluate(async () => {
      const sdk = await import(new URL('/index.js', location.href).href) as typeof import('devolve-sdk');
      const animation = await import(new URL('/animation.js', location.href).href) as typeof import('devolve-sdk/animation');
      const baseline = await (await fetch('/spec/launch-strike.json')).json();
      const did = 'did:plc:player', collection = 'com.example.workshop.action';
      const uri = 'at://' + did + '/' + collection + '/launch';
      let row: {uri: string; cid: string; value: unknown} | null = null;
      let reads = 0, writes = 0;
      const player = sdk.Devolve.authorizedPlayer({
        did, pdsUrl: location.origin,
        async fetch(url, init) {
          const request = new Request(url, init);
          if (request.method === 'GET') {
            reads++;
            return row ? Response.json(row) : Response.json({error:'RecordNotFound'}, {status:400});
          }
          const body = await request.json();
          if (body.swapRecord !== (row?.cid ?? null))
            return Response.json({error:'InvalidSwap'}, {status:400});
          if (body.collection !== collection || body.rkey !== 'launch' ||
              body.record.$type !== collection || typeof body.record.animation !== 'string')
            throw new Error('Unexpected public record');
          row = { uri, cid: 'v' + ++writes, value: body.record };
          return Response.json({uri, cid: row.cid});
        },
      });
      const store = animation.publicAnimationStore(await player.publicRecords(collection));
      const open = (features: import('devolve-sdk/animation').AnimationFeatures) =>
        animation.openSlot({
          store, slot: 'launch', session: crypto.randomUUID(), baseline, features,
          bindings: {actor:{start:[0,0,0],end:[0,0,-2]}},
          active: () => true, changed() {}, preview() {},
        });
      const flags = { editor: true, read: true, write: true };
      const first = await open(flags), stale = await open(flags);
      const draft = first.draft!;
      const {session, slot, revision} = await draft.tools.animation_get.handler({}) as Record<string,unknown>;
      await draft.tools.animation_patch.handler({session,slot,expectedRevision:revision,
        requestId:'edit', operations:[{op:'setKeyValue',track:'jump',key:'j1',value:1.75}]});
      const preview = draft.clip.sample(300).actor.position[1];
      const cid = await first.save({confirmed:true,expectedRevision:1});
      let rejected = false;
      try { await stale.save({confirmed:true,expectedRevision:0}); } catch { rejected = true; }
      first.close();
      stale.close();
      const before = JSON.stringify(row);
      const off = await open({ write: true });
      const fallback = off.clip.sample(300).actor.position[1];
      off.close();
      const restored = await open({read:true});
      const height = restored.clip.sample(300).actor.position[1];
      restored.close();
      return { cid, preview, rejected, reads, writes, fallback, height, survived: before === JSON.stringify(row) };
    });
    assert.deepEqual(result, {cid:'v1', preview:1.75, rejected:true, reads:3, writes:1,
      fallback:1.2, height:1.75, survived:true});
  } finally {
    await browser.close();
  }
});
