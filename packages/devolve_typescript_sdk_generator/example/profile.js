import { createDraft } from './animation.js';

// Run only on an explicit local test URL. No draft contents leave the page.
export async function profile({ seek, vectors, engine, draft }, rig, ready) {
  const output = document.getElementById('message');
  const report = async (data) => {
    output.textContent =
      data.stage === 'end' ? '500 draft cycles complete' : (data.message ?? 'Testing…');
    await fetch('/profile', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ engine, ...data }),
    });
  };
  const frame = () => new Promise(requestAnimationFrame);
  async function cycle(count) {
    for (let i = 0; i < count; i++) {
      const session = createDraft({
        session: 'round' + i,
        slot: 'test',
        baseline: draft.document,
        bindings: vectors.bindings,
        effects: vectors.effects,
        rig,
        active: () => true,
        changed() {},
        preview: (_, ms) => seek(ms),
      });
      try {
        session.edit([{ op: 'setKeyValue', track: 'glow', key: 'g1', value: 6 }]);
        await session.tools.animation_sample.handler({ targets: ['outlet'] });
        await session.tools.animation_preview.handler({ action: 'seek', timeMs: 500 });
      } finally {
        session.close();
      }
      if (i % 5 === 4) await frame();
    }
    await new Promise((resolve) => setTimeout(resolve, 500));
  }
  try {
    const cost = [],
      intervals = [];
    let maxError = 0;
    const clip = draft.clip;
    let last = await frame();
    for (let i = 0; i <= 120; i++) {
      const now = await frame();
      intervals.push(now - last);
      last = now;
      const t = (1000 * i) / 120;
      const expected = clip.sampleFrame(t).world.outlet.slice(12, 15);
      const start = performance.now();
      const { socket, effect } = seek(t);
      cost.push(performance.now() - start);
      if (effect !== (t >= 250 && t < 750)) throw new Error('Pulse timing');
      expected.forEach((v, j) => {
        maxError = Math.max(maxError, Math.abs(v - socket[j]));
      });
    }
    const p95 = (list) => list.sort((a, b) => a - b)[Math.ceil(0.95 * list.length) - 1];
    await cycle(10);
    await report({
      stage: 'warm',
      ready,
      maxError,
      p95: p95(cost),
      interval: p95(intervals),
      width: innerWidth,
      overflow: document.documentElement.scrollWidth > innerWidth,
    });
    for (let i = 1; i <= 5; i++) {
      await cycle(100);
      await report({ stage: i === 5 ? 'end' : 'sample', cycles: 100 * i });
    }
  } catch (error) {
    await report({ stage: 'error', message: String(error).slice(0, 160) });
  }
}
