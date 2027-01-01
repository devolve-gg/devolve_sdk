import assert from 'node:assert/strict';
import { compile, validate } from 'devolve-sdk/animation';
import doc from 'devolve-sdk/animation/spec/launch-strike.json' with { type: 'json' };
import vectors from 'devolve-sdk/animation/spec/vectors.json' with { type: 'json' };
const bindings = { actor: vectors.actor };
const clip = compile(doc, bindings, ['landing-dust']);
for (const [t, ...xyz] of vectors.samples) {
  const pose = clip.sample(t).actor;
  xyz.forEach((x, i) => assert.ok(Math.abs(x - pose.position[i]) < 0.0001));
  assert.deepEqual(pose.scale, [1, 1, 1]);
}
for (const { path, value } of vectors.invalid) {
  const input = structuredClone(doc);
  const parts = path.split('.');
  const last = parts.pop();
  parts.reduce((o, k) => o[k], input)[last] = value;
  assert.equal(validate(input, bindings)[0].code, 'invalid_document', path);
}
for (const hz of [30, 60, 120]) {
  const first = clip.start(),
    second = clip.start();
  const cues = [];
  for (let i = 0; i <= hz; i++) cues.push(...first.advance((i * 1000) / hz).events);
  assert.deepEqual(
    cues.map((e) => [e.id, e.t]),
    vectors.events,
  );
  assert.deepEqual(first.seek(300).events, []);
  assert.deepEqual(second.advance(550).events, []);
  assert.deepEqual(second.advance(850).events, cues);
  first.dispose();
  second.dispose();
}
console.log('Animation parity passed');

import { readFileSync } from 'node:fs';
import { readGlb, createDraft } from 'devolve-sdk/animation';
import fixture from 'devolve-sdk/animation/spec/gripper.json' with { type: 'json' };
import cases from 'devolve-sdk/animation/spec/gripper-vectors.json' with { type: 'json' };

const bytes = readFileSync(new URL(import.meta.resolve('devolve-sdk/animation/spec/gripper.glb')));
const rig = readGlb(new Uint8Array(bytes), cases.catalog);
assert.throws(() => readGlb(new Uint8Array(bytes.subarray(0, 31)), cases.catalog));
assert.deepEqual(validate(fixture, cases.bindings, cases.effects, rig), []);
const articulated = compile(fixture, cases.bindings, cases.effects, rig);
for (const row of cases.samples) {
  const frame = articulated.sampleFrame(row.ms);
  row.outlet.forEach((x, i) => assert.ok(Math.abs(x - frame.world.outlet[12 + i]) < 1e-5));
  assert.equal(frame.activeEffects.length > 0, row.active);
}
assert.deepEqual(
  articulated
    .start(true)
    .advance(950)
    .events.map((e) => [e.id, e.t]),
  cases.events,
);
assert.deepEqual(
  articulated
    .start()
    .advance(950)
    .events.map((e) => e.id),
  ['probe', 'hit'],
);
const draft = createDraft({
  baseline: fixture,
  bindings: cases.bindings,
  effects: cases.effects,
  rig,
  session: 'test',
  slot: 'demo',
  active: () => true,
  preview: () => {},
  changed: () => {},
});
assert.deepEqual((await draft.tools.animation_scene.handler({})).sockets, ['outlet']);
const numeric = await draft.tools.animation_sample.handler({ targets: ['outlet'] });
assert.ok(Buffer.byteLength(JSON.stringify(numeric)) < 4096);
console.log(
  'Articulated module parity passed, socket sample bytes',
  Buffer.byteLength(JSON.stringify(numeric)),
);
draft.close();

import { openSlot, publicAnimationStore } from 'devolve-sdk/animation';
let row = null,
  requests = 0;
const records = {
  async load() {
    requests++;
    return row;
  },
  async save(key, value, options) {
    assert.equal(key, 'inspect');
    assert.deepEqual(options, row ? { expectedCid: row.cid } : { createOnly: true });
    row = { cid: 'cid' + ++requests, value: { $type: 'com.example.workshop.action', ...value } };
    return row.cid;
  },
};
const options = {
  store: publicAnimationStore(records),
  baseline: fixture,
  bindings: cases.bindings,
  rig,
  effects: cases.effects,
  session: 'session',
  slot: 'inspect',
  active: () => true,
  changed() {},
  preview() {},
};
const features = { editor: true, read: true, write: true, effects: true };
const session = await openSlot({ ...options, features });
assert.equal(session.source, 'empty');
assert.ok(session.canSave);
const editor = session.draft;
assert.equal(editor.edit([{ op: 'setKeyValue', track: 'glow', key: 'g1', value: 6 }]).revision, 1);
await assert.rejects(session.save({ expectedRevision: 1, confirmed: false }));
await assert.rejects(session.save({ expectedRevision: 0, confirmed: true }));
await session.save({ expectedRevision: 1, confirmed: true });
assert.equal(editor.dirty, false);
editor.edit([{ op: 'rename', id: 'inspectAgain' }]);
await session.save({ expectedRevision: 2, confirmed: true });
const snapshot = JSON.stringify(row);
session.close();
assert.equal(session.canSave, false);
assert.equal((await editor.tools.animation_get.handler({})).code, 'session_expired');
const before = requests;
const disabled = await openSlot(options);
assert.equal(disabled.draft, null);
assert.equal(requests, before);
assert.equal(disabled.clip.sampleFrame(500).poses.shell.emissive, 5);
disabled.close();
const viewer = await openSlot({ ...options, features: { read: true } });
assert.equal(viewer.source, 'saved');
assert.equal(viewer.clip.sampleFrame(500).poses.shell.emissive, 6);
assert.deepEqual(viewer.clip.sampleFrame(500).activeEffects, []);
assert.deepEqual(
  viewer.clip.eventsBetween(0, 950).map((e) => e.id),
  ['hit'],
);
viewer.close();
const restored = await openSlot({ ...options, features });
assert.equal(restored.clip.sampleFrame(500).activeEffects[0].id, 'probe');
assert.equal(restored.draft.document.id, 'inspectAgain');
assert.equal(JSON.stringify(row), snapshot);
restored.close();
row.value.extra = 'future';
const unknown = await openSlot({ ...options, features });
assert.equal(unknown.canSave, false);
unknown.close();
console.log('Public animation store, flags and rig rollback passed');
