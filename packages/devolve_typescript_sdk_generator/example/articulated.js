import { readGlb, createDraft } from './animation.js';
const el = (id) => document.getElementById(id);
const engine =
  new URLSearchParams(location.search).get('engine') === 'babylon' ? 'babylon' : 'three';
const [doc, vectors, buffer] = await Promise.all([
  fetch('/gripper.json').then((r) => r.json()),
  fetch('/gripper-vectors.json').then((r) => r.json()),
  fetch('/gripper.glb').then((r) => r.arrayBuffer()),
]);
const rig = readGlb(new Uint8Array(buffer), vectors.catalog);
const adapter = await import('./rig-' + engine + '.js');
const scene = await adapter.mount(document.querySelector('canvas'), buffer);
let active = true,
  time = 500,
  player,
  origin,
  audio,
  request;
for (const id of [...Object.keys(vectors.bindings), ...rig.nodes.map((n) => n.id)]) {
  el('node').add(new Option(id, id));
}
el('node').value = 'outlet';
const draft = createDraft({
  session: crypto.randomUUID(),
  slot: doc.id,
  baseline: doc,
  bindings: vectors.bindings,
  effects: vectors.effects,
  rig,
  active: () => active,
  changed: refresh,
  preview: (a, t) => {
    if (a === 'play') play(t, false);
    else seek(a === 'pause' ? time : a === 'stop' ? 0 : t);
  },
});
function draw(frame) {
  time = frame.timeMs;
  scene.draw(frame);
  el('clock').textContent = Math.round(time) + ' ms';
  el('time').value = time;
  el('position').textContent =
    'XYZ  ' +
    frame.world[el('node').value]
      .slice(12, 15)
      .map((n) => n.toFixed(3))
      .join('  ');
  return scene.read();
}
function stop() {
  cancelAnimationFrame(request);
  player?.dispose();
  player = null;
  el('play').textContent = 'Play';
}
function seek(t) {
  stop();
  return draw(draft.clip.sampleFrame(t));
}
function refresh() {
  const frame = draft.clip.sampleFrame(500);
  el('angle').value = Math.round(
    (Math.atan2(frame.poses.hinge.rotation[0], frame.poses.hinge.rotation[3]) * 360) / Math.PI,
  );
  el('source').textContent =
    (draft.document.native ? 'Embedded · open' : 'Keyed · hinge') + '  /  r' + draft.revision;
  seek(time);
}
// An optional, non-musical mechanical click. Only an explicit Play gesture
// starts the audio context. Automated previews and scrubbing are silent.
function sound(cue) {
  if (cue.kind !== 'audio' || cue.ref !== 'click' || !audio || !el('audio').checked) return;
  const samples = audio.createBuffer(1, Math.ceil(audio.sampleRate * 0.035), audio.sampleRate);
  const pcm = samples.getChannelData(0);
  for (let i = 0; i < pcm.length; i++)
    pcm[i] = 0.25 * (cue.gain ?? 1) * Math.exp((-8 * i) / pcm.length) * (Math.random() * 2 - 1);
  const node = audio.createBufferSource();
  node.buffer = samples;
  node.connect(audio.destination);
  node.onended = () => node.disconnect();
  node.start();
}
function play(t, audible) {
  stop();
  player = draft.clip.start(audible);
  if (t > 0) draw(player.seek(t));
  else draw(player.advance(0));
  el('play').textContent = 'Pause';
  origin = performance.now() - t;
  function tick(now) {
    if (!active || !player) return;
    const frame = player.advance(Math.max(t, now - origin));
    draw(frame);
    frame.events.forEach(sound);
    if (frame.timeMs >= draft.clip.durationMs) stop();
    else request = requestAnimationFrame(tick);
  }
  request = requestAnimationFrame(tick);
}
el('play').onclick = () => {
  if (player) return stop();
  const enabled = el('audio').checked;
  if (enabled) {
    audio ??= new AudioContext();
    void audio.resume();
  }
  play(time >= draft.clip.durationMs ? 0 : time, enabled);
};
el('node').onchange = () => seek(time);
el('time').oninput = (e) => seek(+e.target.value);
el('key').onclick = () => {
  if (!el('angle').reportValidity()) return;
  const angle = (Number(el('angle').value) * Math.PI) / 360;
  const q = [Math.sin(angle), 0, 0, Math.cos(angle)];
  const ops = draft.document.native
    ? [
        { op: 'setNative', native: null },
        {
          op: 'addTrack',
          track: {
            target: 'hinge',
            id: 'jaw',
            channel: 'rotation',
            keys: [
              { id: 'j0', t: 125, value: [0, 0, 0, 1] },
              { id: 'j1', t: 500, value: q },
              { id: 'j2', t: 875, value: [0, 0, 0, 1] },
            ],
          },
        },
      ]
    : [{ op: 'setKeyValue', track: 'jaw', key: 'j1', value: q }];
  el('message').textContent = draft.edit(ops).code ?? '';
  seek(500);
};
el('undo').onclick = () => draft.undo();
el('redo').onclick = () => draft.redo();
el('reset').onclick = () => draft.edit([{ op: 'reset' }]);
function dispose() {
  if (!active) return;
  active = false;
  stop();
  draft.close();
  scene.dispose();
  if (audio) void audio.close();
}
window.addEventListener('pagehide', dispose, { once: true });
refresh();
window.gripper = { seek, draft, vectors, dispose, engine };

if (new URLSearchParams(location.search).get('profile') === '1') {
  const ready = performance.now();
  const { profile } = await import('./profile.js');
  await profile(window.gripper, rig, ready);
}
