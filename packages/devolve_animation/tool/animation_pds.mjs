// Optional integration drill. Resolve the pinned upstream PDS from a separate
// npm prefix so that it never becomes a game or SDK dependency.
import { createRequire } from 'node:module';
import { randomBytes } from 'node:crypto';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { pathToFileURL } from 'node:url';
import net from 'node:net';

if (!process.argv[2]) throw new Error('Pass the isolated npm prefix');
const local = createRequire(resolve(process.argv[2], 'package.json'));
const pdsModule = local.resolve('@atproto/pds');
const { PDS } = await import(pathToFileURL(pdsModule));
const { P256Keypair, Secp256k1Keypair } = await import(
  pathToFileURL(createRequire(pdsModule).resolve('@atproto/crypto'))
);
const secret = () => randomBytes(32).toString('hex');
const dataDirectory = await mkdtemp(join(tmpdir(), 'workshop-pds-'));
const did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
const config = {
  hostname: 'localhost',
  devMode: true,
  dataDirectory,
  blobstoreDiskLocation: join(dataDirectory, 'blobs'),
  jwtSecret: secret(),
  adminPassword: secret(),
  dpopSecret: secret(),
  plcRotationKeyK256PrivateKeyHex: secret(),
  didPlcUrl: 'http://127.0.0.1:1',
  crawlers: [],
  inviteRequired: false,
  disableSsrfProtection: false,
};

async function run(phase, state) {
  const socket = net.createServer();
  socket.listen(0, '127.0.0.1');
  await once(socket, 'listening');
  const { port } = socket.address();
  let pds;
  try {
    pds = await PDS.fromEnv({ ...config, port });
    await pds.start({ socket });
    if (phase === 'write') {
      const ctx = pds.ctx;
      await ctx.actorStore.create(
        did,
        await Secp256k1Keypair.create({ exportable: true }),
        await P256Keypair.create({ exportable: true }),
      );
      const commit = await ctx.actorStore.transact(did, (tx) => tx.repo.createRepo([]));
      const { accessJwt } = await ctx.accountManager.createAccountAndSession({
        did,
        handle: 'tester.test',
        email: 'local@example.invalid',
        password: secret(),
        repoCid: commit.cid,
        repoRev: commit.rev,
        deactivated: false,
      });
      state.token = accessJwt;
    }
    const child = spawn('dart', ['tool/check_animation_pds.dart'], {
      stdio: ['pipe', 'pipe', 'inherit'],
    });
    let output = '';
    child.stdout.on('data', (chunk) => (output += chunk));
    child.stdin.end(JSON.stringify({ ...state, phase, did, port }) + '\n');
    const [code] = await once(child, 'close');
    if (code !== 0) throw new Error('PDS check failed in ' + phase);
    if (phase === 'write') Object.assign(state, JSON.parse(output));
    else console.log(output.trim());
  } finally {
    await pds?.destroy();
    socket.close();
  }
}
try {
  const state = {};
  await run('write', state);
  await run('recover', state);
} finally {
  await rm(dataDirectory, { recursive: true, force: true });
}
