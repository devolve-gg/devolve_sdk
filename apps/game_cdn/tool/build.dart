import 'dart:io';

import '../../../tool/compile_js.dart';
import '../../../tool/build_node_host.dart';

Future<void> main(List<String> args) async {
  final root = File.fromUri(Platform.script).parent.parent;
  await dartCommand(root, [
    'pub',
    'get',
    if (args.contains('--offline')) '--offline',
  ]);
  await compileJsModule(
    root,
    'tool/release_rules.dart',
    'release_rules.mjs',
    exports: '''
const rules = runtime.__devolveModule;
export default rules;
export const { collection, catalog } = rules.collections;
export const { maxManifest, maxBuild, maxFile, blueskyMaxBlobBytes } = rules.limits;
export const {
  gatewayOrigin, validDid, validRecordCid, validBlobCid,
  validPath: pathOK, validOperationName, workerValue: workerDescriptor,
  collectionValues: releaseCollections, keyForManifest: manifestKey,
  urlForGame: gameURL, fileCid, sha256Hex,
} = rules;
export const cidOfDigest = (digest) => rules.cidOfDigest(new Uint8Array(digest));
''',
  );
  await compileJsModule(
    root,
    'tool/gateway_runtime.dart',
    'gateway_runtime.mjs',
  );
  await compileJsModule(root, 'tool/identity.dart', 'identity.mjs');
  await compileJsModule(
    root,
    'tool/public_fetch.dart',
    'public_fetch.mjs',
    imports: """
import { resolve4 } from "node:dns/promises";
import { BlockList, isIPv4 } from "node:net";
import { request } from "node:https";
import { Readable } from "node:stream";
""",
    exports: """
export const { publicAddress, publicFetch } = runtime.__devolveModule({
  resolve4, blockList: () => new BlockList(), isIPv4, request,
  toWeb: (response) => Readable.toWeb(response, {
    strategy: { highWaterMark: 65536, size: chunk => chunk.byteLength },
  }),
});
""",
  );
  await buildNodeHost(
    root,
    imports: '''
import { publicFetch } from "./public_fetch.mjs";
import { createHash, randomUUID } from "node:crypto";
import { open, unlink } from "node:fs/promises";
import { tmpdir } from "node:os";
import { Duplex } from "node:stream";
import { brotliCompressSync, gzipSync, createBrotliCompress, createGzip, constants } from "node:zlib";
const brotli = { params: { [constants.BROTLI_PARAM_QUALITY]: 5 } };
const compress = (coding, body) => body.pipeThrough(Duplex.toWeb(
  coding === "br" ? createBrotliCompress(brotli) : createGzip()
));
const encode = (coding, bytes) => coding === "br" ? brotliCompressSync(bytes, brotli) : gzipSync(bytes);
''',
    extraArguments:
        ', { createHash, randomUUID, open, unlink, tmpdir, compress, encode }',
    bindingName: 'createHost',
    port: 8081,
  );
  final assets = Directory('${root.path}/public');
  await assets.create(recursive: true);
  for (final (input, output) in [
    ('player.dart', 'player.js'),
    ('frame.dart', 'player-frame.js'),
  ]) {
    await dartCommand(root, [
      'compile',
      'js',
      '--no-source-maps',
      '-O2',
      '-o',
      '${assets.path}/$output',
      'web/$input',
    ]);
    final deps = File('${assets.path}/$output.deps');
    if (await deps.exists()) await deps.delete();
  }
  await dartCommand(root, ['tool/build_worker.dart']);
}
