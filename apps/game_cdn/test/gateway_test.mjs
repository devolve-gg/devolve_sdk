import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import test from 'node:test';

import runtime from '../build/gateway_runtime.mjs';
import { cidOfDigest, fileCid, gameURL, manifestKey } from '../build/release_rules.mjs';
import { createHost } from '../build/selfhost.mjs';

const origins = {
  GAME_ORIGIN: 'https://games.example.com',
  PUBLISHER_ORIGIN: 'https://publisher.example.com',
  APPVIEW_ORIGIN: 'https://appview.example.com',
};

test('host discovery advertises the configured public service origins', async () => {
  const res = await runtime.fetch(new Request('https://api.example.com/.well-known/devolve-hosting'), {
    ...origins,
    STORAGE_PDS_ORIGIN: 'https://pds.example.com',
    WORKER_SESSION_URL: 'https://worlds.example.com',
  });
  assert.equal(res.status, 200);
  const discovery = await res.json();
  assert.deepEqual(discovery.origins, {
    gateway: 'https://games.example.com',
    publisher: 'https://publisher.example.com',
    appview: 'https://appview.example.com',
    storagePds: 'https://pds.example.com',
    realtime: 'https://worlds.example.com',
  });
  assert.deepEqual(discovery.services, ['physics']);
});

test('missing or invalid moderation settings stop Node startup and deny edge releases', async () => {
  const build = gameURL('b', 'did:plc:' + 'd'.repeat(24), '0'.repeat(32), origins.GAME_ORIGIN);
  for (const value of [
    undefined, '', 'http://appview.example.com', 'https://user@appview.example.com',
    'https://appview.example.com/path', 'https://appview.example.com?query',
    'https://appview.example.com#fragment', 'https://appview.example.com:99999',
  ]) {
    const env = { ...origins, APPVIEW_ORIGIN: value };
    assert.throws(() => createHost(env), /APPVIEW_ORIGIN/);
    let calls = 0;
    env.PUBLIC_FETCH = async () => { calls++; return new Response(null, { status: 503 }); };
    for (const path of ['', 'release.json', 'files/index.html']) {
      const res = await runtime.fetch(new Request(build + path), env);
      assert.equal(res.status, 503);
      assert.equal(res.headers.get('cache-control'), 'no-store');
    }
    assert.equal(calls, 0);
  }
  assert.throws(() => createHost({
    ...origins, APPVIEW_ORIGIN: 'https://appview.example.com:8443',
  }), /APPVIEW_ORIGIN/);
});

const callback = '/api/agent-auth/callback';
const approval = 'state=fixture&iss=https%3A%2F%2Fissuer.example.com&code=approved%2Bvalue';
const handoff = (query, env = origins) => runtime.fetch(
  new Request(origins.GAME_ORIGIN + callback + '?' + query), env,
);

function checkReceipt(res, status) {
  assert.equal(res.status, status);
  assert.equal(res.headers.get('cache-control'), 'no-store');
  assert.equal(res.headers.get('referrer-policy'), 'no-referrer');
  assert.match(res.headers.get('content-type'), /^text\/plain/);
  assert.equal(res.headers.get('x-content-type-options'), 'nosniff');
  assert.match(res.headers.get('content-security-policy'), /default-src 'none'/);
  for (const name of ['set-cookie', 'location', 'refresh', 'access-control-allow-origin']) {
    assert.equal(res.headers.has(name), false);
  }
}

test('agent callback sends only approval fields and returns a local receipt', async t => {
  const upstream = t.mock.method(globalThis, 'fetch', async () => new Response('publisher content', {
    headers: {
      'Cache-Control': 'public, max-age=600',
      'Content-Type': 'text/html',
      'Set-Cookie': 'example=value',
      'Access-Control-Allow-Origin': '*',
      Refresh: '1',
    },
  }));
  const res = await handoff(approval + '&extra=discard');
  checkReceipt(res, 200);
  assert.match(await res.text(), /^Response received\./);
  const [url, options] = upstream.mock.calls[0].arguments;
  assert.equal(url.origin, origins.PUBLISHER_ORIGIN);
  assert.equal(url.pathname, callback);
  assert.deepEqual(Object.fromEntries(url.searchParams), {
    state: 'fixture', iss: 'https://issuer.example.com', code: 'approved+value',
  });
  assert.equal(options.credentials, 'omit');
  assert.equal(options.cache, 'no-store');
  assert.equal(options.redirect, 'manual');
  assert.ok(options.signal);
  const denied = await handoff('state=fixture&error=access_denied&error_description=private');
  checkReceipt(denied, 200);
  assert.match(await denied.text(), /^Authorization declined\./);
  assert.deepEqual(Object.fromEntries(upstream.mock.calls[1].arguments[0].searchParams), {
    state: 'fixture', error: 'access_denied',
  });
  assert.equal(upstream.mock.callCount(), 2);
});

test('agent callback refuses ambiguous responses and invalid publisher origins locally', async t => {
  const upstream = t.mock.method(globalThis, 'fetch', async () => new Response());
  for (const value of [undefined, '', 'http://portal.example.com', origins.GAME_ORIGIN,
    'https://portal.example.com/callback', 'https://user@portal.example.com']) {
    checkReceipt(await handoff(approval, { ...origins, PUBLISHER_ORIGIN: value }), 503);
  }
  for (const query of [
    'state=x', 'error=access_denied', 'state=x&code=y', 'state=&error=x',
    approval + '&state=second', approval + '&code=second', approval + '&error=denied',
  ]) {
    checkReceipt(await handoff(query), 400);
  }
  assert.equal(upstream.mock.callCount(), 0);
});

test('agent callback does not expose redirects, publisher errors or transport details', async t => {
  const upstream = t.mock.method(globalThis, 'fetch', async () => assert.fail('unexpected fetch'));
  for (const [reply, expected] of [
    [() => Response.redirect(origins.PUBLISHER_ORIGIN), 502],
    [() => new Response('private', { status: 400 }), 400],
    [() => { throw new Error('private'); }, 502],
  ]) {
    upstream.mock.mockImplementationOnce(async () => reply());
    const res = await handoff(approval);
    checkReceipt(res, expected);
    assert.equal(await res.text(), 'Could not deliver the authorization response.');
  }
  assert.equal(upstream.mock.callCount(), 3);
});

test('agent links and framing require a secure publisher, including on archived games', async () => {
  const did = 'did:plc:' + 'e'.repeat(24);
  const files = await Promise.all(['index.html', 'guide.md'].map(async path => ({
    path, blob: {
      $type: 'blob', ref: { $link: await fileCid(Uint8Array.of(1)) },
      size: 1, mimeType: 'text/plain',
    },
  })));
  const value = {
    $type: 'gg.devolve.game.build', entry: 'index.html', files,
    agent: { label: 'Design', instructions: 'guide.md', collection: 'org.fixture.creation', blobTypes: [] },
  };
  const key = await manifestKey(value);
  const release = { uri: `at://${did}/${value.$type}/${key}`, cid: 'bafyrei' + 'e'.repeat(52), value };
  const base = gameURL('g', did, 'al5sejmco4lf3', origins.GAME_ORIGIN) + 'at/' + key + '/';
  const get = (path, settings = {}) => runtime.fetch(new Request(base + path), {
    ...origins,
    PUBLIC_FETCH: async () => Response.json({ blocked: false }),
    GAME_ARCHIVE: { get: () => ({ release }) },
    ...settings,
  });
  assert.equal((await get('', { APPVIEW_ORIGIN: undefined })).status, 503);
  const meta = await (await get('agent/oauth-client.json')).json();
  assert.deepEqual(meta.redirect_uris, [origins.GAME_ORIGIN + callback]);
  assert.ok((await (await get('agent/instructions')).text()).includes(origins.PUBLISHER_ORIGIN));
  for (const value of [undefined, 'http://publisher.example.com']) {
    const settings = { PUBLISHER_ORIGIN: value };
    const shell = await get('', settings);
    assert.equal(shell.status, 200);
    assert.match(shell.headers.get('content-security-policy'), /frame-ancestors 'none'/);
    assert.doesNotMatch(await shell.text(), /Copy instructions/);
    assert.equal((await get('agent/instructions', settings)).status, 503);
    assert.equal((await get('agent/oauth-client.json', settings)).status, 503);
  }
});

test('hosted games can connect to Relay and Physics, with Wasm sockets reserved for room builds', async () => {
  const did = 'did:plc:' + 'e'.repeat(24);
  async function policy(room, session) {
    const files = await Promise.all(['index.html', 'backend/world.wasm'].map(async path => ({
      path, blob: {
        $type: 'blob', ref: { $link: await fileCid(new Uint8Array(8)) },
        size: 8, mimeType: path.endsWith('.wasm') ? 'application/wasm' : 'text/html',
      },
    })));
    const value = { $type: 'gg.devolve.game.build', entry: 'index.html', files };
    if (room) {
      value.services = ['stateless-worker', 'stateful-worker'];
      value.worker = {
        module: 'backend/world.wasm', abi: 1, operations: {},
        world: { callers: ['guest', 'player'], capacity: 32, tickHz: 0 },
      };
    }
    const key = await manifestKey(value);
    const release = { uri: `at://${did}/${value.$type}/${key}`, cid: 'bafyrei' + 'e'.repeat(52), value };
    const url = gameURL('g', did, 'al5sejmco4lf3', origins.GAME_ORIGIN) + 'at/' + key + '/';
    const shell = await runtime.fetch(new Request(url), {
      ...origins, WORKER_EXECUTOR_URL: 'https://executor.example.com', WORKER_SESSION_URL: session,
      PUBLIC_FETCH: async () => Response.json({ blocked: false }),
      GAME_ARCHIVE: { get: () => ({ release }) },
    });
    assert.equal(shell.status, 200);
    return shell.headers.get('content-security-policy').match(/connect-src [^;]+/)[0];
  }
  const base = "connect-src 'self' https:";
  const sockets = (host) => ['play', 'relay', 'physics', 'agent/backhaul']
    .map((path) => ` wss://${host}/${path}/`).join('');
  assert.equal(await policy(false, 'https://rooms.example.com'),
    base + sockets('rooms.example.com'));
  assert.equal(await policy(true, 'https://rooms.example.com:8443'),
    base + ' wss://rooms.example.com:8443/wasm/' + sockets('rooms.example.com:8443'));
  assert.equal(await policy(true, 'http://rooms.example.com'),
    base + sockets('realtime.devolve.gg'));
  assert.equal(await policy(true, undefined),
    base + ' wss://executor.example.com/wasm/' + sockets('executor.example.com'));
});

test('hosted games can compile browser Wasm and start blob workers in the opaque frame', async () => {
  const did = 'did:plc:' + 'e'.repeat(24);
  const wasm = Uint8Array.of(0, 97, 115, 109, 1, 0, 0, 0);
  const wasmCid = await fileCid(wasm);
  const value = {
    $type: 'gg.devolve.game.build', entry: 'index.html',
    files: [
      { path: 'index.html', blob: {
        $type: 'blob', ref: { $link: await fileCid(Uint8Array.of(1)) },
        mimeType: 'text/html', size: 1,
      } },
      { path: 'engine.wasm', blob: {
        $type: 'blob', ref: { $link: wasmCid }, mimeType: 'application/wasm', size: wasm.length,
      } },
    ],
  };
  const key = await manifestKey(value);
  const release = { uri: `at://${did}/${value.$type}/${key}`, cid: 'bafyrei' + 'e'.repeat(52), value };
  const base = gameURL('g', did, 'al5sejmco4lf3', origins.GAME_ORIGIN) + 'at/' + key + '/';
  const env = {
    ...origins,
    PUBLIC_FETCH: async () => Response.json({ blocked: false }),
    GAME_ARCHIVE: { get: () => ({ release }), bytes: () => wasm },
  };

  const shell = await runtime.fetch(new Request(base), env);
  assert.equal(shell.status, 200);
  const policy = shell.headers.get('content-security-policy').split('; ');
  assert.ok(policy.includes("script-src 'self' 'wasm-unsafe-eval'"));
  assert.ok(policy.includes("script-src-elem 'self' blob:"));
  assert.ok(policy.includes("worker-src 'self' blob:"));
  assert.ok(policy.includes("style-src 'self' 'unsafe-inline'"));
  assert.ok(policy.includes("font-src 'self'"));
  assert.equal(shell.headers.get('cross-origin-embedder-policy'), 'require-corp');
  assert.match(await shell.text(), /sandbox="allow-scripts allow-pointer-lock allow-downloads"/);

  const asset = await runtime.fetch(new Request(base + 'files/engine.wasm'), env);
  assert.equal(asset.status, 200);
  assert.equal(asset.headers.get('content-type'), 'application/wasm');
  assert.equal(asset.headers.get('access-control-allow-origin'), '*');
  assert.deepEqual(new Uint8Array(await asset.arrayBuffer()), wasm);
  env.GAME_ARCHIVE.stream = async () => new Response(new Uint8Array(wasm.length));
  assert.equal((await runtime.fetch(new Request(base + 'files/engine.wasm'), env)).status, 502);
  env.GAME_ARCHIVE.stream = async () => new Response(wasm);
  const partial = await runtime.fetch(new Request(base + 'files/engine.wasm', {
    headers: { Range: 'bytes=0-3' },
  }), env);
  assert.equal(partial.status,206);
  assert.deepEqual(new Uint8Array(await partial.arrayBuffer()),wasm.slice(0,4));
});

for (const backend of ['memory', 'edge']) {
  test(`a cross-repository catalog reuses verified releases and files (${backend})`, async (t) => {
    if (backend === 'edge') {
      const entries = new Map();
      const prior = globalThis.caches;
      globalThis.caches = { default: {
        match: async (key) => entries.get(key)?.clone(),
        put: async (key, response) => entries.set(key, response.clone()),
      } };
      t.after(() => { globalThis.caches = prior; });
    }
    await checkGateway();
  });
}

async function checkGateway() {
  const publisher = 'did:plc:' + 'a'.repeat(24);
  const storage = 'did:plc:' + 'b'.repeat(24);
  const game = 'al5sejmco4lf3';
  const gateway = 'https://games.example.com';
  const cid = 'bafyrei' + 'a'.repeat(52);
  const contents = new Map([
    ['index.html', '<h1>Cross-repo game</h1>'],
    ['media.bin', 'Game asset bytes'],
  ]);
  const files = await Promise.all([...contents].map(async ([path, data]) => ({
    path,
    blob: {
      $type: 'blob',
      ref: { $link: await fileCid(new Uint8Array(Buffer.from(data))) },
      mimeType: 'application/octet-stream',
      size: Buffer.byteLength(data),
    },
  })));
  const manifest = {
    $type: 'gg.devolve.game.build',
    entry: 'index.html',
    name: 'Cross-repo game',
    playerCollections: ['com.example.game.progress', 'com.example.game.avatar'],
    files,
  };
  const buildKey = await manifestKey(manifest);
  const buildUri = `at://${storage}/${manifest.$type}/${buildKey}`;
  const catalog = 'gg.devolve.game.catalog';
  let blockedDid = null;
  let expectedCid = cid;
  let tamper = false;
  let manifestReads = 0, listingReads = 0, catalogCid;
  // What AppView announces on the moderation call. Absent means an AppView
  // without the setting: the gateway keeps reporting on.
  let browserReporting = true;
  const blobReads = [];
  const env = {
    APPVIEW_ORIGIN: 'https://appview.example.com',
    PUBLIC_FETCH: async (url) => {
      const params = url.searchParams;
      if (url.hostname === 'appview.example.com') {
        assert.equal(url.pathname, '/v1/moderation');
        return Response.json({
          blocked: params.get('did') === blockedDid, catalogCid,
          ...(browserReporting === undefined ? {} : { browserReporting }),
        });
      }
      if (url.hostname === 'plc.directory') {
        const did = url.pathname.slice(1);
        assert.ok([publisher, storage].includes(did));
        return Response.json({
          id: did,
          service: [{
            id: '#atproto_pds',
            type: 'AtprotoPersonalDataServer',
            serviceEndpoint: did === publisher ? 'https://primary.example.com' : 'https://storage.example.com',
          }],
        });
      }
      if (params.get('collection') === catalog) {
        listingReads++;
        assert.equal(url.hostname, 'primary.example.com');
        assert.equal(params.get('repo'), publisher);
        return Response.json({
          uri: `at://${publisher}/${catalog}/${game}`,
          cid,
          value: { $type: catalog, build: { uri: buildUri, cid: expectedCid } },
        });
      }
      assert.equal(url.hostname, 'storage.example.com');
      if (params.get('collection') === manifest.$type) {
        manifestReads++;
        assert.equal(params.get('repo'), storage);
        return Response.json({ uri: buildUri, cid, value: manifest });
      }
      assert.equal(url.pathname, '/xrpc/com.atproto.sync.getBlob');
      assert.equal(params.get('did'), storage);
      const row = files.find((file) => file.blob.ref.$link === params.get('cid'));
      assert.ok(row);
      blobReads.push(row.path);
      return new Response(tamper ? 'X'.repeat(row.blob.size) : contents.get(row.path));
    },
  };
  const play = gameURL('g', publisher, game, gateway);
  const get = (url) => runtime.fetch(new Request(url), env);
  const shell = await get(play);
  assert.equal(shell.status, 200);
  assert.equal(shell.headers.get('cross-origin-resource-policy'), 'cross-origin');
  assert.ok(shell.headers.get('content-security-policy').includes("frame-ancestors 'none'"));
  const html = await shell.text();
  assert.ok(html.includes('<meta name="robots" content="noindex">'));
  assert.ok(html.includes(`g/${publisher}/${game}`));
  // The shell reports play analytics only when both attributes are there.
  assert.ok(html.includes(`data-game="at://${publisher}/${catalog}/${game}"`));
  assert.ok(html.includes('data-build-cid="'));
  const playerClient = play + 'oauth-client.json';
  assert.ok(html.includes(`data-oauth-client="${playerClient}"`));
  const authorization = await get(playerClient);
  assert.equal(authorization.status, 200);
  const metadata = await authorization.json();
  assert.equal(metadata.client_id, playerClient);
  assert.equal(metadata.client_name, 'Cross-repo game');
  assert.equal(metadata.token_endpoint_auth_method, 'none');
  assert.equal(metadata.dpop_bound_access_tokens, true);
  assert.deepEqual(metadata.redirect_uris, [gateway + '/oauth/callback']);
  assert.deepEqual(metadata.scope.split(' '), [
    'atproto', 'repo:gg.devolve.world', 'repo:com.example.game.avatar',
    'repo:com.example.game.progress', 'blob:*/*',
    'rpc:gg.devolve.auth.createSession?aud=did:web:appview.example.com%23devolve',
  ]);
  const oauthCallback = await get(gateway + '/oauth/callback?code=private&state=fixture');
  assert.equal(oauthCallback.status, 200);
  assert.doesNotMatch(await oauthCallback.text(), /private|fixture/);

  const framedShell = await runtime.fetch(new Request(play), {
    ...env,
    PUBLISHER_ORIGIN: 'https://portal.example.com/publish/',
  });
  assert.ok(
    framedShell.headers
      .get('content-security-policy')
      .includes("frame-ancestors 'self' https://portal.example.com"),
  );
  const release = gameURL('b', storage, buildKey, gateway);
  assert.ok(html.includes(release));
  assert.equal(manifestReads, 1);
  tamper = true;
  assert.equal((await get(`${release}files/media.bin`)).status, 502);
  tamper = false;
  for (const [path, data] of contents) {
    const response = await get(`${release}files/${path}`);
    assert.equal(response.headers.get('cache-control'), 'public, max-age=31536000, immutable');
    assert.equal(await response.text(), data);
  }
  assert.deepEqual(blobReads, ['media.bin', 'index.html', 'media.bin']);
  const alias = await get(`${play}files/media.bin`);
  assert.equal(await alias.text(), contents.get('media.bin'));

  const stable = play + 'files/media.bin?devolve-cid=' + files[1].blob.ref.$link;
  const reusable = await get(stable);
  assert.match(reusable.headers.get('cache-control'),/immutable/);
  assert.equal(await reusable.text(),contents.get('media.bin'));
  assert.equal((await get(stable+'x')).status,404);
  assert.equal(manifestReads, 1);
  assert.equal(blobReads.length, 3);

  catalogCid = cid;
  const before = listingReads;
  assert.equal((await get(play)).status, 200);
  assert.equal((await get(play)).status, 200);
  assert.equal(listingReads, before + 1);
  catalogCid = 'bafyrei' + 'd'.repeat(52);
  expectedCid = 'bafyrei' + 'b'.repeat(52);
  assert.equal((await get(play)).status, 404);
  assert.equal(listingReads, before+2);
  catalogCid = undefined;
  expectedCid = cid;
  blockedDid = storage;
  assert.equal((await get(play)).status, 451);
  blockedDid = publisher;
  assert.equal((await get(play)).status, 451);
  blockedDid = null;
  tamper = true;
  assert.equal(await (await get(`${release}files/media.bin`)).text(), contents.get('media.bin'));
  const cached = new Request(`${release}files/media.bin`);
  const unconfigured = await runtime.fetch(cached, { ...env, APPVIEW_ORIGIN: undefined });
  assert.equal(unconfigured.status, 503);
  assert.equal(unconfigured.headers.get('cache-control'), 'no-store');
  blockedDid = storage;
  assert.equal((await get(`${release}files/media.bin`)).status, 451);
  assert.equal(blobReads.length, 3);

  // `hub.analytics.browserReporting: false`, announced on the moderation
  // call. The game is still served — the switch is about reporting, not
  // access — and `data-game` stays, because the shell sends it as the OAuth
  // game hint. Only `data-build-cid` goes, which is what the shell needs to
  // start telemetry at all: with it absent the page never posts.
  blockedDid = null;
  browserReporting = false;
  const noReport = await get(play);
  assert.equal(noReport.status, 200);
  const noReportHtml = await noReport.text();
  assert.ok(noReportHtml.includes(`data-game="at://${publisher}/${catalog}/${game}"`));
  assert.ok(!noReportHtml.includes('data-build-cid'));
  assert.ok(noReportHtml.includes(`data-oauth-client="${play}oauth-client.json"`));
  // An AppView old enough not to send the field keeps reporting on.
  browserReporting = undefined;
  const legacy = await get(play);
  assert.equal(legacy.status, 200);
  assert.ok((await legacy.text()).includes('data-build-cid'));
  browserReporting = true;
}

async function releaseFixture(assets, read, startup) {
  const did = 'did:plc:' + 'c'.repeat(24);
  const files = Object.entries({ 'index.html': Buffer.from('test'), ...assets })
    .map(([path, bytes]) => ({
      path,
      blob: {
        $type: 'blob',
        ref: { $link: cidOfDigest(createHash('sha256').update(bytes).digest()) },
        mimeType: 'application/octet-stream',
        size: bytes.length,
      },
    }));
  const manifest = { $type: 'gg.devolve.game.build', entry: 'index.html', files, ...(startup ? {startup} : {}) };
  const key = await manifestKey(manifest);
  const state = { blocked: false, reads: 0 };
  const transport = async (url) => {
    if (url.hostname === 'appview.example.com') return Response.json({ blocked: state.blocked });
    if (url.hostname === 'plc.directory') return Response.json({
      id: did,
      service: [{ id: '#atproto_pds', type: 'AtprotoPersonalDataServer', serviceEndpoint: 'https://storage.example.com' }],
    });
    if (url.searchParams.has('collection')) return Response.json({
      uri: `at://${did}/${manifest.$type}/${key}`,
      cid: 'bafyrei' + 'c'.repeat(52),
      value: manifest,
    });
    assert.equal(url.pathname, '/xrpc/com.atproto.sync.getBlob');
    const file = files.find(f => f.blob.ref.$link === url.searchParams.get('cid'));
    state.reads++;
    return read(assets[file.path], state.reads);
  };
  const root = new URL(gameURL('b', did, key, origins.GAME_ORIGIN));
  return { state, transport, root };
}

// All PDS traffic is in-process and only the Node test's loopback listener opens a socket.
async function nodeFixture(t, assets, read) {
  const { state, transport, root } = await releaseFixture(assets, read);
  const server = createHost(origins, transport);
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => {
    server.close();
    server.closeAllConnections();
  });
  const base = 'http://127.0.0.1:' + server.address().port + root.pathname + 'files/';
  state.base = base;
  state.get = (path, options) => fetch(base + path, { signal: AbortSignal.timeout(10000), ...options });
  return state;
}

async function edgeFixture(t, assets, read) {
  const { state, transport, root } = await releaseFixture(assets, read);
  const entries = new Map();
  // Consume the response during put(), just like a streaming host cache.
  // Each match must hand out an independent stream, even on a shared miss.
  const cache = {
    async put(key, response) {
      const chunks = [];
      for await (const chunk of response.body) {
        chunks.push(chunk);
        if (key.includes('/blob/')) state.onWrite?.(chunk);
      }
      entries.set(key, { chunks, headers: response.headers });
    },
    async match(key) {
      const entry = entries.get(key);
      if (!entry) return;
      return new Response(ReadableStream.from(entry.chunks), { headers: entry.headers });
    },
    async delete(key) { return entries.delete(key); },
  };
  const env = { ...origins, PUBLIC_FETCH: transport, GAME_BLOB_CACHE: cache };
  state.get = (path, options) => runtime.fetch(new Request(root + 'files/' + path, options), env);
  return Object.assign(state, { env, cache, entries });
}

for (const [name, fixture] of [['Node', nodeFixture], ['Edge', edgeFixture]]) {
  test(`${name} shares small misses and handles independent ranges`, async t => {
    const data = Buffer.alloc(1024 * 1024, 31);
    const big = Buffer.concat([data, Buffer.from('end')]);
    const host = await fixture(t, { 'main.bin': data, 'big.bin': big }, async bytes => {
      await new Promise(resolve => setTimeout(resolve, 25));
      return new Response(bytes);
    });
    const range = (path, value) => host.get(path, { headers: { Range: value } });
    const responses = await Promise.all(Array.from({length: 8}, (_, i) =>
      range('main.bin', `bytes=${i}-${i + 2}`)));
    for (const [i, response] of responses.entries()) {
      assert.equal(response.status, 206);
      assert.equal(response.headers.get('content-range'), `bytes ${i}-${i+2}/${data.length}`);
      assert.deepEqual(Buffer.from(await response.arrayBuffer()), data.subarray(i, i+3));
    }
    assert.equal(host.reads, 1);
    assert.equal((await range('main.bin', 'bytes=1048576-')).status, 416);
    assert.equal(await (await range('big.bin', 'bytes=-3')).text(), 'end');
    assert.equal(await (await range('big.bin', 'bytes=1048577-')).text(), 'nd');
    assert.equal(host.reads, 2);
    host.blocked = true;
    assert.equal((await range('big.bin', 'bytes=-1')).status, 451);
  });

  test(`${name} shares verified large blobs across independent readers and checks moderation on every request`, async t => {
    const data = Buffer.alloc(17 * 1024 * 1024 + 11);
    for (let i = 0; i < data.length; i += 4096) data.writeUInt32LE(i, i);
    const host = await fixture(t, { 'clip.mp4': data, 'alias.bin': data }, bytes => {
      let offset = 0;
      return new Response(new ReadableStream({
        pull(controller) {
          if (offset >= bytes.length) return controller.close();
          controller.enqueue(bytes.subarray(offset, offset + 65003));
          offset += 65003;
        },
      }));
    });
    const head = await host.get('clip.mp4', { method: 'HEAD' });
    assert.equal(head.headers.get('content-length'), String(data.length));
    assert.equal(host.reads, 0);
    const [first, second, third] = await Promise.all([
      host.get('clip.mp4'), host.get('alias.bin'), host.get('clip.mp4'),
    ]);
    assert.equal(first.status, 200);
    await first.body.cancel();
    assert.equal(second.headers.get('content-type'), 'application/octet-stream');
    assert.equal(third.headers.get('content-type'), 'video/mp4');
    for (const res of [third, second, await host.get('clip.mp4')]) {
      assert.equal(res.status, 200);
      assert.ok(data.equals(Buffer.from(await res.arrayBuffer())));
    }
    host.blocked = true;
    assert.equal((await host.get('clip.mp4')).status, 451);
    assert.equal(host.reads, 1);
  });

  test(`${name} rejects corrupt, truncated and oversized downloads before serving bytes and retries cleanly`, async t => {
    const data = Buffer.alloc(2 * 1024 * 1024, 7);
    const host = await fixture(t, { 'asset.bin': data }, (bytes, attempt) => {
      if (attempt === 1) return new Response('missing', { status: 404 });
      if (attempt === 2) return new Response(Buffer.alloc(bytes.length));
      if (attempt === 3) return new Response(bytes.subarray(1));
      if (attempt === 4) return new Response(Buffer.alloc(bytes.length + 1));
      return new Response(bytes);
    });
    for (const status of [404, 502, 502, 502]) {
      const response = await host.get('asset.bin');
      assert.equal(response.status, status);
      assert.equal(response.headers.get('cache-control'), 'no-store');
      assert.equal((await response.arrayBuffer()).byteLength, 0);
    }
    assert.ok(data.equals(Buffer.from(await (await host.get('asset.bin')).arrayBuffer())));
    assert.equal(host.reads, 5);
  });

  test(`${name} limits distinct blob downloads, bounds the queue and recovers after overload`, async t => {
    const data = Buffer.alloc(1024 * 1024 + 37);
    const files = Object.fromEntries(Array.from({ length: 37 }, (_, i) =>
      [i + '.bin', name === 'Node' ? Buffer.from([i]) : data.subarray(i)]));
    const gate = Promise.withResolvers();
    t.after(() => gate.resolve());
    let active = 0, peak = 0;
    const host = await fixture(t, files, async bytes => {
      peak = Math.max(peak, ++active);
      await gate.promise;
      active--;
      return new Response(bytes);
    });
    const requests = Object.keys(files).map(path => host.get(path));
    const busy = await Promise.race(requests);
    assert.equal(busy.status, 503);
    assert.equal(busy.headers.get('cache-control'), 'no-store');
    assert.equal(host.reads, 4);
    gate.resolve();
    const responses = await Promise.all(requests);
    assert.equal(peak, 4);
    assert.equal(responses.filter(res => res.status === 200).length, 36);
    const retry = await host.get(responses.indexOf(busy) + '.bin');
    assert.equal(retry.status, 200);
    assert.equal(host.reads, 37);
    await Promise.all([...responses, retry].map(r => r.body?.cancel()));
  });

  test(`${name} bounds callers waiting on the same download and drops a failed result`, async t => {
    const data = name === 'Node' ? Buffer.from('logo') : Buffer.alloc(1024 * 1024 + 1, 17);
    const gate = Promise.withResolvers();
    t.after(() => gate.resolve());
    const host = await fixture(t, { 'logo.png': data }, async (bytes, attempt) => {
      if (attempt === 1) {
        await gate.promise;
        return new Response('bad!');
      }
      return new Response(bytes);
    });
    const requests = Array.from({ length: 65 }, () => host.get('logo.png'));
    const busy = await Promise.race(requests);
    assert.equal(busy.status, 503);
    assert.equal(busy.headers.get('cache-control'), 'no-store');
    gate.resolve();
    const responses = await Promise.all(requests);
    assert.equal(responses.filter(res => res.status === 502).length, 64);
    assert.equal(host.reads, 1);
    for (let i = 0; i < 2; i++) {
      assert.ok(data.equals(Buffer.from(await (await host.get('logo.png')).arrayBuffer())));
    }
    assert.equal(host.reads, 2);
  });
}

test('Edge stages chunks before the origin finishes and waits for verification before serving', { timeout: 5000 }, async t => {
  const data = Buffer.alloc(2 * 1024 * 1024, 9);
  const firstWrite = Promise.withResolvers();
  const finish = Promise.withResolvers();
  const host = await edgeFixture(t, { 'asset.bin': data }, bytes => new Response(new ReadableStream({
    async start(controller) {
      controller.enqueue(bytes.subarray(0, 65536));
      await finish.promise;
      controller.enqueue(bytes.subarray(65536));
      controller.close();
    },
  })));
  host.onWrite = firstWrite.resolve;
  let served = false;
  const pending = host.get('asset.bin').then(res => { served = true; return res; });
  assert.equal((await firstWrite.promise).length, 65536);
  assert.equal(served, false);
  assert.ok(![...host.entries.keys()].some(key => key.includes('/blob/')));
  finish.resolve();
  assert.ok(data.equals(Buffer.from(await (await pending).arrayBuffer())));
  const object = [...host.entries.keys()].find(key => key.includes('/verified/' + data.length + '/'));
  assert.ok(host.entries.delete(object));
  assert.ok(data.equals(Buffer.from(await (await host.get('asset.bin')).arrayBuffer())));
  assert.equal(host.reads, 2);
});

test('Edge recovers if a disconnected request stops running mid-download', { timeout: 3000 }, async t => {
  const data = Buffer.alloc(1024 * 1024 + 1, 25);
  const started = Promise.withResolvers();
  const release = Promise.withResolvers();
  t.after(() => release.resolve());
  const host = await edgeFixture(t, { 'asset.bin': data }, async (bytes, attempt) => {
    if (attempt === 1) {
      started.resolve();
      await release.promise;
      return new Response(null, { status: 404 });
    }
    return new Response(bytes);
  });
  const first = host.get('asset.bin');
  await started.promise;
  // Simulate the runtime dropping the first request and its timers.
  const later = Date.now() + 6000;
  t.mock.method(Date, 'now', () => later);
  const retry = await host.get('asset.bin');
  assert.equal(retry.status, 200);
  assert.ok(data.equals(Buffer.from(await retry.arrayBuffer())));
  release.resolve();
  assert.equal((await first).status, 404);
  assert.equal((await host.get('asset.bin')).status, 200);
  assert.equal(host.reads, 2);
});

test('Edge refuses to buffer large files when storage is unavailable, then recovers', async t => {
  const data = Buffer.alloc(2 * 1024 * 1024, 11);
  const host = await edgeFixture(t, { 'asset.bin': data }, bytes => new Response(bytes));
  const put = host.cache.put;
  host.env.GAME_BLOB_CACHE = undefined;
  assert.equal((await host.get('asset.bin')).status, 503);
  assert.equal(host.reads, 0);
  host.env.GAME_BLOB_CACHE = host.cache;
  for (const mode of ['throw', 'discard']) {
    host.cache.put = async (key, response) => {
      if (!key.includes('/blob/')) return put(key, response);
      if (mode === 'throw') throw new Error('cache full');
      await response.body.pipeTo(new WritableStream());
    };
    const res = await host.get('asset.bin');
    assert.equal(res.status, 503);
    assert.equal(res.headers.get('cache-control'), 'no-store');
    assert.equal((await res.arrayBuffer()).byteLength, 0);
  }
  host.cache.put = put;
  assert.ok(data.equals(Buffer.from(await (await host.get('asset.bin')).arrayBuffer())));
});

test('Edge cancels an interrupted cache write and retries after a broken origin stream', async t => {
  const data = Buffer.alloc(2 * 1024 * 1024, 12);
  let cancelled = false;
  const host = await edgeFixture(t, { 'asset.bin': data }, (bytes, attempt) => {
    if (attempt === 1) return new Response(new ReadableStream({
      start(controller) { controller.enqueue(bytes.subarray(0, 65536)); },
      cancel() { cancelled = true; },
    }));
    if (attempt === 2) return new Response(new ReadableStream({
      start(controller) { controller.enqueue(bytes.subarray(0, 65536)); },
      pull(controller) { controller.error(new Error('interrupted')); },
    }));
    return new Response(bytes);
  });
  const put = host.cache.put;
  host.cache.put = async (key, response) => {
    if (!key.includes('/blob/')) return put(key, response);
    const reader = response.body.getReader();
    await reader.read();
    await reader.cancel();
  };
  assert.equal((await host.get('asset.bin')).status, 503);
  assert.equal(cancelled, true);
  host.cache.put = put;
  assert.equal((await host.get('asset.bin')).status, 502);
  assert.ok(![...host.entries.keys()].some(key => key.includes('/blob/')));
  assert.ok(data.equals(Buffer.from(await (await host.get('asset.bin')).arrayBuffer())));
  assert.equal(host.reads, 3);
});

test('Node evicts least recently used temporary files at the file limit', async t => {
  const buffer = Buffer.alloc(1024 * 1024 + 65, 9);
  const files = Object.fromEntries(Array.from({ length: 65 }, (_, i) =>
    [i + '.bin', buffer.subarray(i)]));
  const host = await nodeFixture(t, files, bytes => new Response(bytes));
  async function check(index) {
    const path = index + '.bin';
    const response = await host.get(path);
    assert.equal(response.status, 200);
    assert.ok(files[path].equals(Buffer.from(await response.arrayBuffer())));
  }
  for (let i = 0; i < 64; i++) await check(i);
  await check(0);
  await check(64);
  await check(0);
  assert.equal(host.reads, 65);
  await check(1);
  assert.equal(host.reads, 66);
});

// ---- play events ----------------------------------------------------------

// The proxy uses the host fetch (an internal hop), not PUBLIC_FETCH, so the
// test swaps globalThis.fetch to observe what it forwards.
async function withFetch(replacement, run) {
  const original = globalThis.fetch;
  globalThis.fetch = replacement;
  try { return await run(); } finally { globalThis.fetch = original; }
}

const playRoute = origins.GAME_ORIGIN + '/v1/play-events';
const playPost = (body, settings = {}) => runtime.fetch(new Request(playRoute, {
  method: 'POST', body, headers: { 'content-type': 'application/json' },
}), { ...origins, ...settings });

test('play events are forwarded to AppView and answered 204', async () => {
  const seen = [];
  const res = await withFetch(async (url, init) => {
    seen.push({ url: String(url), method: init.method, body: new TextDecoder().decode(init.body) });
    return new Response(null, { status: 204 });
  }, () => playPost('{"v":1,"events":[]}'));
  assert.equal(res.status, 204);
  assert.equal(res.headers.get('cache-control'), 'no-store');
  assert.equal(seen.length, 1);
  assert.equal(seen[0].url, origins.APPVIEW_ORIGIN + '/v1/play-events');
  assert.equal(seen[0].method, 'POST');
  assert.equal(seen[0].body, '{"v":1,"events":[]}');
});

test('play events send HMAC client key and never raw IP when proxy secret is set', async () => {
  const seen = [];
  const res = await withFetch(async (url, init) => {
    seen.push({ headers: new Headers(init.headers) });
    return new Response(null, { status: 204 });
  }, () => runtime.fetch(new Request(origins.GAME_ORIGIN + '/v1/play-events', {
    method: 'POST',
    body: '{"v":1,"events":[]}',
    headers: { 'CF-Connecting-IP': '203.0.113.42' },
  }), { ...origins, PLAY_EVENTS_PROXY_SECRET: 'test-proxy-secret-value' }));
  assert.equal(res.status, 204);
  assert.equal(seen.length, 1);
  assert.equal(seen[0].headers.get('x-devolve-play-proxy'), 'test-proxy-secret-value');
  const key = seen[0].headers.get('x-devolve-client-key');
  assert.match(key, /^[0-9a-f]{32}$/);
  assert.equal(seen[0].headers.get('cf-connecting-ip'), null);
  assert.equal(seen[0].headers.get('x-forwarded-for'), null);
});

test('play events are 204 even when AppView is down, slow to answer, or absent', async () => {
  // Upstream error.
  let res = await withFetch(async () => new Response(null, { status: 500 }), () => playPost('{}'));
  assert.equal(res.status, 204);
  // Upstream throws.
  res = await withFetch(async () => { throw new Error('connection refused'); }, () => playPost('{}'));
  assert.equal(res.status, 204);
  // No AppView configured: nothing to forward to, still 204, nothing sent.
  let sent = 0;
  res = await withFetch(async () => { sent++; return new Response(null); }, () =>
    playPost('{}', { APPVIEW_ORIGIN: undefined }));
  assert.equal(res.status, 204);
  assert.equal(sent, 0);
});

test('an oversize play batch is dropped at the gateway, not forwarded', async () => {
  let sent = 0;
  const res = await withFetch(async () => { sent++; return new Response(null); }, () =>
    playPost(JSON.stringify({ v: 1, events: [], pad: 'x'.repeat(9 * 1024) })));
  assert.equal(res.status, 204);
  assert.equal(sent, 0);
});

test('play events reject non-POST methods and answer preflight', async () => {
  for (const method of ['GET', 'HEAD', 'PUT', 'DELETE']) {
    const res = await runtime.fetch(new Request(playRoute, { method }), origins);
    assert.equal(res.status, 405, method);
  }
  const preflight = await runtime.fetch(new Request(playRoute, { method: 'OPTIONS' }), origins);
  assert.equal(preflight.status, 204);
  assert.equal(preflight.headers.get('access-control-allow-origin'), '*');
  assert.equal(preflight.headers.get('access-control-allow-methods'), 'POST');
});

test('sandboxed game CDN serves Disallow-all robots.txt for GET and HEAD', async () => {
  const get = await runtime.fetch(new Request('https://games.example.com/robots.txt'), origins);
  assert.equal(get.status, 200);
  assert.equal(get.headers.get('content-type'), 'text/plain; charset=utf-8');
  assert.equal(get.headers.get('cache-control'), 'public, max-age=86400');
  assert.equal(await get.text(), 'User-agent: *\nDisallow: /\n');

  const head = await runtime.fetch(new Request('https://games.example.com/robots.txt', { method: 'HEAD' }), origins);
  assert.equal(head.status, 200);
  assert.equal(await head.text(), '');
});

test('Node versions the player and negotiates verified game compression', async t => {
  const data = Buffer.from('hello game'.repeat(2048));
  const host = await nodeFixture(t, { 'main.js': data }, bytes => new Response(bytes));
  const shell = await (await fetch(new URL('../',host.base))).text();
  assert.match(shell, /rel="preload" as="fetch"/);
  const script = shell.match(/src="(\/player.js\?v=[a-f0-9]{64})"/)[1];
  for (const [accept, expected] of [['gzip, br','br'], ['br;q=0, gzip','gzip'], ['identity',null]]) {
    const options = {headers:{'Accept-Encoding':accept}};
    const player = await fetch(new URL(script,host.base),options);
    assert.match(player.headers.get('cache-control'), /immutable/);
    assert.equal(player.headers.get('content-encoding'),expected);
    assert.ok((await player.text()).length > 10000);
    const asset = await host.get('main.js',options);
    assert.equal(asset.headers.get('content-encoding'),expected);
    assert.equal(asset.headers.get('vary'),'Accept-Encoding');
    assert.deepEqual(Buffer.from(await asset.arrayBuffer()), data);
  }
  assert.equal(host.reads,1);
});

test('preview warms the entry and critical set without fetching deferred files', async () => {
  const assets = {
    'index.html': Buffer.from('<h1>Play</h1>'),
    'loader.js': Buffer.from('ready()'),
    'level.bin': Buffer.from('later'),
  };
  const {root,transport,state} = await releaseFixture(assets, bytes => new Response(bytes),
    {critical:['loader.js'], deferred:['level.bin']});
  const get = tail => runtime.fetch(new Request(root + tail), {...origins, PUBLIC_FETCH:transport});
  const response = await get('preview/al5sejmco4lf3/readiness.json');
  assert.equal(response.status,200);
  assert.equal((await response.json()).warmed,2);
  const shell = await (await get('')).text();
  assert.match(shell,/data-startup=.*loader\.js/);
  assert.doesNotMatch(shell.match(/data-startup="[^"]*"/)[0],/level\.bin/);
  assert.match(shell,/data-deferred="[^"]*level\.bin/);
  assert.equal(await (await get('files/loader.js')).text(), 'ready()');
  assert.equal(state.reads,2);
});
