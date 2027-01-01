import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

import { chromium } from '../../../tool/integration/node_modules/playwright/index.mjs';
import runtime from '../build/gateway_runtime.mjs';

const root = fileURLToPath(new URL('../', import.meta.url));
const portal = 'https://devolve.example.com';
const cdn = 'https://cdn.devolve.example.com';
const appView = 'https://api.devolve.example.com';
const pds = 'https://pds.example.com';
const issuer = 'https://auth.example.com';
const did = 'did:plc:cccccccccccccccccccccccc';
const handle = 'alice.example.com';
const clientId = `${cdn}/oauth-client.json`;
const callback = `${cdn}/oauth/callback`;
const requestUri = 'urn:ietf:params:oauth:request_uri:fixture';
const isolationHeaders = {
  'cross-origin-opener-policy': 'same-origin',
  'cross-origin-embedder-policy': 'require-corp',
  'cross-origin-resource-policy': 'cross-origin',
  'permissions-policy': 'cross-origin-isolated=*',
};
const corsHeaders = {
  'access-control-allow-origin': '*',
  'access-control-allow-methods': 'GET, POST, OPTIONS',
  'access-control-allow-headers': '*',
  'cross-origin-resource-policy': 'cross-origin',
};

test('Link handle reaches OAuth from the embedded and cross-origin-isolated player', async t => {
  const temp = await mkdtemp(join(tmpdir(), 'devolve-player-oauth-'));
  t.after(() => rm(temp, { recursive: true, force: true }));
  const fixture = join(temp, 'game.js');
  execFileSync('dart', [
    'compile', 'js', '-O2', '--no-source-maps', '-o', fixture,
    'test/player_oauth_game.dart',
  ], { cwd: root, stdio: 'inherit' });
  // Chrome can fetch an isolated srcdoc frame's scripts outside Playwright's
  // route interception. Embed the exact compiled fixtures, as the npm SDK test does.
  const scriptUrl = bytes => 'data:text/javascript;base64,' + bytes.toString('base64');
  const frameScript = scriptUrl(await readFile(join(root, 'public/player-frame.js')));
  const gameScript = scriptUrl(await readFile(fixture));
  const scripts = new Map([
    ['/player.js', await readFile(join(root, 'public/player.js'))],
  ]);
  const browser = await chromium.launch({ channel: process.env.CHROME_CHANNEL ?? 'chrome' });
  t.after(() => browser.close());
  const context = await browser.newContext();
  let state;
  let pushed = 0;
  const json = (route, body, status = 200) => route.fulfill({
    json: body, status, headers: corsHeaders,
  });
  await context.route('**/*', async route => {
    const request = route.request();
    const url = new URL(request.url());
    if (request.method() === 'OPTIONS') {
      return route.fulfill({ status: 204, headers: corsHeaders });
    }
    if (url.origin === portal && url.pathname === '/') {
      return route.fulfill({
        contentType: 'text/html', headers: isolationHeaders,
        body: `<!doctype html><iframe title="Game shell" allow="cross-origin-isolated"
          src="${cdn}/play" width="600" height="400"></iframe>`,
      });
    }
    if (url.origin === cdn) {
      if (url.pathname === '/play') {
        return route.fulfill({
          contentType: 'text/html',
          headers: {
            ...isolationHeaders,
            'content-security-policy': `default-src 'none'; script-src 'self' data:; connect-src 'self' https:; frame-src 'self'; frame-ancestors ${portal}`,
          },
          // Use the real player and frame scripts with the same isolation and
          // sandbox settings as the published Game CDN shell.
          body: `<!doctype html><script src="/player.js" defer></script>
            <main data-entry="${cdn}/game.html" data-assets="${cdn}/"
              data-frame-script="${frameScript}" data-appview="${appView}"
              data-oauth-client="${clientId}" data-scope="fixture"
              data-realtime-origin="https://realtime.devolve.example.com">
              <iframe title="Game" allow="cross-origin-isolated; fullscreen; autoplay; gamepad"
                sandbox="allow-scripts allow-pointer-lock allow-downloads"></iframe><output></output>
            </main>`,
        });
      }
      if (url.pathname === '/game.html') {
        return route.fulfill({
          contentType: 'text/html',
          body: `<!doctype html><button>Link handle</button><output></output>
            <script src="${gameScript}" crossorigin="anonymous" defer></script>`,
        });
      }
      if (scripts.has(url.pathname)) {
        return route.fulfill({
          contentType: 'text/javascript', headers: corsHeaders,
          body: scripts.get(url.pathname),
        });
      }
      if (url.pathname === '/oauth-client.json') {
        return json(route, {
          client_id: clientId, client_name: 'OAuth test game',
          client_uri: cdn, application_type: 'web', redirect_uris: [callback],
          token_endpoint_auth_method: 'none', dpop_bound_access_tokens: true,
          scope: `atproto repo:gg.devolve.world blob:*/* rpc:gg.devolve.auth.createSession?aud=did:web:api.devolve.example.com%23devolve`,
        });
      }
      if (url.pathname === '/oauth/callback') {
        const response = await runtime.fetch(new Request(url), {
          GAME_ORIGIN: cdn, PUBLISHER_ORIGIN: portal, APPVIEW_ORIGIN: appView,
        });
        return route.fulfill({
          status: response.status, headers: Object.fromEntries(response.headers),
          body: await response.text(),
        });
      }
    }
    if (url.origin === 'https://public.api.bsky.app' &&
        url.pathname === '/xrpc/com.atproto.identity.resolveHandle') {
      assert.equal(url.searchParams.get('handle'), handle);
      return json(route, { did });
    }
    if (url.origin === 'https://plc.directory' && url.pathname === `/${did}`) {
      return json(route, {
        id: did, alsoKnownAs: [`at://${handle}`],
        service: [{ id: '#atproto_pds', type: 'AtprotoPersonalDataServer', serviceEndpoint: pds }],
      });
    }
    if (url.origin === pds && url.pathname === '/.well-known/oauth-protected-resource') {
      return json(route, { authorization_servers: [issuer] });
    }
    if (url.origin === issuer) {
      if (url.pathname === '/.well-known/oauth-authorization-server') {
        return json(route, {
          issuer, authorization_endpoint: `${issuer}/oauth/authorize`,
          pushed_authorization_request_endpoint: `${issuer}/oauth/par`,
          token_endpoint: `${issuer}/oauth/token`,
        });
      }
      if (url.pathname === '/oauth/par') {
        assert.equal(request.method(), 'POST');
        assert.ok(request.headers().dpop);
        const body = new URLSearchParams(request.postData());
        assert.equal(body.get('login_hint'), handle);
        assert.equal(body.get('client_id'), clientId);
        state = body.get('state');
        assert.ok(state);
        pushed++;
        return json(route, { request_uri: requestUri, expires_in: 60 }, 201);
      }
      if (url.pathname === '/oauth/authorize') {
        assert.equal(url.searchParams.get('request_uri'), requestUri);
        assert.equal(url.searchParams.get('client_id'), clientId);
        const declined = new URL(callback);
        declined.search = new URLSearchParams({ state, iss: issuer, error: 'access_denied' });
        return route.fulfill({
          contentType: 'text/html',
          body: `<!doctype html><h1>Authorize test game</h1>
            <a href="${declined.href.replaceAll('&', '&amp;')}">Decline</a>`,
        });
      }
    }
    return route.fulfill({ status: 404, body: 'Unexpected fixture request' });
  });

  const page = await context.newPage();
  await page.goto(portal);
  const shell = page.frameLocator('iframe[title="Game shell"]');
  const game = shell.frameLocator('iframe[title="Game"]');
  const link = game.getByRole('button', { name: 'Link handle' });
  await link.waitFor();
  assert.equal(await page.evaluate(() => crossOriginIsolated), true);
  const shellFrame = page.frame({ url: `${cdn}/play` });
  assert.ok(shellFrame);
  assert.equal(await shellFrame.evaluate(() => crossOriginIsolated), true);
  assert.equal(await link.evaluate(() => location.href), 'about:srcdoc');

  const popupOpened = context.waitForEvent('page');
  await link.click();
  const popup = await popupOpened;
  await popup.waitForURL(url => url.origin === issuer && url.pathname === '/oauth/authorize', {
    timeout: 10_000,
  });
  await popup.getByRole('heading', { name: 'Authorize test game' }).waitFor();
  assert.equal(pushed, 1);
  const popupClosed = popup.waitForEvent('close');
  await popup.getByRole('link', { name: 'Decline' }).click();
  await popupClosed;
  await game.getByText('access_denied', { exact: false }).waitFor();
  assert.equal(await link.isEnabled(), true);
});
