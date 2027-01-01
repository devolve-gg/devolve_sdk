import assert from 'node:assert/strict';
import { chromium } from '../../../tool/integration/node_modules/playwright/index.mjs';
import { serve } from '../example/serve.mjs';

const browser = await chromium.launch({ channel: process.env.CHROME_CHANNEL ?? 'chrome' });
const server = await serve();
try {
  for (const engine of ['three', 'babylon']) {
    const page = await browser.newPage();
    const errors = [];
    page.on('pageerror', (e) => {
      console.error(e.message);
      errors.push(e.message);
    });
    page.on('console', (m) => {
      if (m.type() === 'error') console.error(m.text().slice(0, 250));
    });
    await page.goto('http://127.0.0.1:' + server.address().port + '/rig?engine=' + engine);
    await page.waitForFunction(() => !!window.gripper, null, { timeout: 10000 });
    const startupMs = await page.evaluate(() => performance.now());
    const result = await page.evaluate(() => {
      const { seek, vectors, draft } = window.gripper;
      let maxError = 0;
      function near(actual, expected, t, label) {
        const error = Math.max(...expected.map((x, i) => Math.abs(x - actual[i])));
        if (!(error < 0.0001)) throw new Error(JSON.stringify({ actual, expected, t, label }));
        maxError = Math.max(maxError, error);
      }
      // A loaded transform tree can exist before the shader is ready.
      // Verify the first interactive render contains the actual teal gripper.
      const copy = document.createElement('canvas');
      copy.width = 96;
      copy.height = 48;
      const ctx = copy.getContext('2d');
      seek(500);
      ctx.drawImage(document.querySelector('canvas'), 0, 0, 96, 48);
      const rgba = ctx.getImageData(0, 0, 96, 48).data;
      let teal = 0;
      for (let i = 0; i < rgba.length; i += 4)
        if (rgba[i + 1] > 100 && rgba[i + 1] - rgba[i] > 40) teal++;
      if (teal < 30) throw new Error('Missing model on first draw: ' + teal);
      const frames = [];
      const clip = draft.clip;
      for (const { ms, outlet } of vectors.samples) near(seek(ms).socket, outlet, ms, 'fixture');
      for (const hz of [30, 60, 120]) {
        const player = clip.start(true),
          cues = [];
        for (let i = 0; i <= hz; i++) {
          const t = (i * 1000) / hz;
          const start = performance.now();
          const f = player.advance(t);
          const read = seek(t);
          frames.push(performance.now() - start);
          cues.push(...f.events);
          near(read.socket, f.world.outlet.slice(12, 15), t, 'socket');
          // Vertex 96 has 100% weight on joint 1. Apply the inverse bind
          // translation before the independently computed hinge transform.
          const m = f.world.hinge;
          const expected = [0, 1, 2].map(
            (i) => m[12 + i] - 0.16 * m[i] + 0.06 * m[4 + i] - 1.01 * m[8 + i],
          );
          near(read.vertex, expected, t, 'joint vertex');
          if (read.effect !== (t >= 250 && t < 750) || read.beacon !== t < 900)
            throw new Error('incorrect state at ' + t);
        }
        if (JSON.stringify(cues.map((e) => [e.id, e.t])) !== JSON.stringify(vectors.events))
          throw new Error('event order');
        player.dispose();
      }
      const first = seek(500);
      seek(800);
      near(seek(500).vertex, first.vertex, 500, 'reverse seek');
      frames.sort((a, b) => a - b);
      return { maxError, p95: frames[Math.floor(0.95 * frames.length)], frames: frames.length };
    });
    console.log(engine, result, { startupMs });
    if (process.env.GRIPPER_REPORT) {
      const cdp = await page.context().newCDPSession(page);
      const measure = async () => {
        await cdp.send('HeapProfiler.collectGarbage');
        return (await cdp.send('Runtime.getHeapUsage')).usedSize;
      };
      async function cycle(count) {
        return page.evaluate(async (count) => {
          const { createDraft, readGlb } = await import('/animation.js');
          const { draft, vectors, seek } = window.gripper;
          const rig = readGlb(
            new Uint8Array(await (await fetch('/gripper.glb')).arrayBuffer()),
            vectors.catalog,
          );
          for (let i = 0; i < count; i++) {
            const d = createDraft({
              session: 'cycle' + i,
              slot: 'test',
              baseline: draft.document,
              bindings: vectors.bindings,
              effects: vectors.effects,
              rig,
              active: () => true,
              changed() {},
              preview: (_, ms) => seek(ms),
            });
            d.edit([{ op: 'setKeyValue', track: 'glow', key: 'g1', value: 6 }]);
            await d.tools.animation_sample.handler({ targets: ['outlet'] });
            await d.tools.animation_preview.handler({ action: 'seek', timeMs: 500 });
            d.close();
          }
        }, count);
      }
      await cycle(10);
      const before = await measure();
      await cycle(100);
      console.log('JS heap for 100 draft cycles on one canvas', before, await measure());
      await cdp.detach();
    }
    await page.fill('#angle', '90');
    await page.click('#key');
    const updated = await page.evaluate(() => window.gripper.seek(500));
    assert.ok(Math.abs(updated.socket[1] - 1.6) < 0.0001);
    assert.ok(Math.abs(updated.socket[2] + 0.5) < 0.0001);
    await page.click('#undo');
    assert.ok(await page.evaluate(() => window.gripper.draft.document.native.ref === 'open'));
    await page.click('#redo');
    assert.equal(await page.evaluate(() => window.gripper.draft.revision), 3);
    // Cross a cue under both user playback and an MCP preview, with
    // the visible sound control enabled. Only the former can start audio.
    await page.evaluate(() => {
      window.clicks = 0;
      const original = AudioBufferSourceNode.prototype.start;
      AudioBufferSourceNode.prototype.start = function (...args) {
        ++window.clicks;
        return original.apply(this, args);
      };
      window.gripper.seek(0);
    });
    await page.check('#audio');
    await page.click('#play');
    await page.waitForFunction(() => document.querySelector('#clock').textContent === '1000 ms');
    assert.equal(await page.evaluate(() => window.clicks), 1);
    await page.evaluate(() =>
      window.gripper.draft.tools.animation_preview.handler({ action: 'play', timeMs: 0 }),
    );
    await page.waitForFunction(() => document.querySelector('#play').textContent === 'Play');
    assert.equal(await page.evaluate(() => window.clicks), 1);
    await page.evaluate(() => window.gripper.seek(500));
    if (process.env.GRIPPER_REPORT)
      await page.screenshot({ path: process.env.GRIPPER_REPORT + '-' + engine + '.png' });
    assert.equal(
      await page.evaluate(async () => {
        const { draft, dispose } = window.gripper;
        dispose();
        return (await draft.tools.animation_scene.handler({})).code;
      }),
      'session_expired',
    );
    assert.deepEqual(errors, []);
    await page.close();
  }
} finally {
  await browser.close();
  server.close();
}
