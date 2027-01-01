import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { serve } from '../example/serve.mjs';

const simulator = process.argv[2] ?? 'booted';
const sim = (...args) => execFileSync('xcrun', ['simctl', ...args], { encoding: 'utf8' });
function webProcesses() {
  const rows = sim('spawn', simulator, 'launchctl', 'list').split('\n');
  const safari = rows.find((row) => /UIKitApplication:com.apple.mobilesafari\[/.test(row));
  if (!safari) return {};
  // Simulator WebContent extensions share Safari's launchd_sim parent.
  const ps = (...args) => execFileSync('ps', args, { encoding: 'utf8' }).trim();
  const parent = ps('-p', safari.split(/\s+/)[0], '-o', 'ppid=');
  const processes = ps('-axo', 'pid,ppid,rss,comm').split('\n');
  return Object.fromEntries(
    processes
      .filter((line) => /\/com.apple.WebKit.WebContent$/.test(line))
      .map((line) => line.trim().split(/\s+/))
      .filter(([, ppid]) => ppid === parent)
      .map(([pid, , rss]) => [pid, Number(rss)]),
  );
}

for (const engine of ['three', 'babylon']) {
  const { promise, resolve, reject } = Promise.withResolvers();
  const timer = setTimeout(
    () => reject(new Error('No result. Check Safari on the simulator.')),
    90000,
  );
  let warm;
  const server = await serve(0, (data) => {
    if (data.engine !== engine) return;
    const rssKiB = webProcesses();
    console.log({ ...data, rssKiB });
    if (data.stage === 'warm') warm = data;
    else if (data.stage === 'error') reject(new Error(data.message));
    else if (data.stage === 'end') resolve(data);
  });
  try {
    sim(
      'openurl',
      simulator,
      'http://127.0.0.1:' + server.address().port + '/rig?profile=1&engine=' + engine,
    );
    const result = await promise;
    assert.equal(result.cycles, 500);
    assert.ok(warm.maxError < 1e-4);
    assert.equal(warm.overflow, false);
  } finally {
    clearTimeout(timer);
    server.close();
  }
}
