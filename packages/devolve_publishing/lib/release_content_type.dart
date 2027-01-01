/// Serve the same media types in the game gateway and local developer preview.
library;

String releaseContentType(String filePath) {
  final basename = filePath.split('/').last;
  final dot = basename.lastIndexOf('.');
  final extension = dot > 0 ? basename.substring(dot + 1).toLowerCase() : '';
  return _mime[extension] ?? 'application/octet-stream';
}

const _mime = {
  'html': 'text/html; charset=utf-8',
  'htm': 'text/html; charset=utf-8',
  'js': 'text/javascript',
  'mjs': 'text/javascript',
  'css': 'text/css',
  'json': 'application/json',
  'wasm': 'application/wasm',
  'png': 'image/png',
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'webp': 'image/webp',
  'gif': 'image/gif',
  'svg': 'image/svg+xml',
  'ico': 'image/x-icon',
  'avif': 'image/avif',
  'woff': 'font/woff',
  'woff2': 'font/woff2',
  'mp3': 'audio/mpeg',
  'ogg': 'audio/ogg',
  'wav': 'audio/wav',
  'mp4': 'video/mp4',
  'webm': 'video/webm',
  'txt': 'text/plain; charset=utf-8',
  'md': 'text/plain; charset=utf-8',
  'glb': 'model/gltf-binary',
  'gltf': 'model/gltf+json',
  'webmanifest': 'application/manifest+json',
};
