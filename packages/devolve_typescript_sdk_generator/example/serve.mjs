import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';

const paths = new Map([
  ['/rig', 'articulated.html'],
  ['/profile.js', 'profile.js'],
  ['/articulated.js', 'articulated.js'],
  ['/rig-three.js', 'rig-three.js'],
  ['/rig-babylon.js', 'rig-babylon.js'],
  [
    '/GLTFLoader.js',
    '../../../tool/integration/node_modules/three/examples/jsm/loaders/GLTFLoader.js',
  ],
  [
    '/utils/BufferGeometryUtils.js',
    '../../../tool/integration/node_modules/three/examples/jsm/utils/BufferGeometryUtils.js',
  ],
  [
    '/babylon-loader.js',
    '../../../tool/integration/node_modules/babylonjs-loaders/babylonjs.loaders.min.js',
  ],
  ['/gripper.glb', '../build/spec/gripper.glb'],
  ['/babylon', 'babylon.html'],
  ['/babylon-scene.js', 'babylon-scene.js'],
  ['/babylon.js', '../../../tool/integration/node_modules/babylonjs/babylon.js'],
  ['/', 'index.html'],
  ['/scene.js', 'scene.js'],
  ['/editor.js', 'editor.js'],
  ['/animation.js', '../build/animation.js'],
  ...['launch-strike', 'vectors', 'gripper', 'gripper-vectors'].map((n) => [
    '/' + n + '.json',
    '../build/spec/' + n + '.json',
  ]),
  ...['three.module', 'three.core'].map((n) => [
    '/' + n + '.js',
    '../../../tool/integration/node_modules/three/build/' + n + '.js',
  ]),
]);
export function serve(port = 0, report) {
  const server = createServer(async (req, res) => {
    try {
      if (
        report &&
        req.method === 'POST' &&
        req.url === '/profile' &&
        req.headers.origin === 'http://127.0.0.1:' + server.address().port &&
        req.headers['content-type'] === 'application/json'
      ) {
        let body = '';
        for await (const chunk of req) {
          body += chunk;
          if (body.length > 2048) throw new Error('Report too large');
        }
        report(JSON.parse(body));
        res.writeHead(204);
        res.end();
        return;
      }
      if (req.url === '/favicon.ico') {
        res.writeHead(204);
        res.end();
        return;
      }
      const name = paths.get(req.url.split('?')[0]);
      if (!name) throw new Error();
      const data = await readFile(new URL(name, import.meta.url));
      res.writeHead(200, {
        'Content-Type': name.endsWith('.glb')
          ? 'model/gltf-binary'
          : name.endsWith('js')
            ? 'text/javascript'
            : name.endsWith('json')
              ? 'application/json'
              : 'text/html; charset=utf-8',
      });
      res.end(data);
    } catch {
      res.writeHead(404);
      res.end();
    }
  });
  return new Promise((resolve) => server.listen(port, '127.0.0.1', () => resolve(server)));
}
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const server = await serve(8088);
  console.log('http://127.0.0.1:' + server.address().port);
}
