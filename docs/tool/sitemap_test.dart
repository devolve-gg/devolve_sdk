// Regression test for sitemap.dart. Runs with `dart run tool/sitemap_test.dart`
// from docs/ (dependency-free like code_blocks_test.dart).
import 'dart:io';

import 'sitemap.dart';

var _failures = 0;

void check(String name, bool condition, [String detail = '']) {
  final status = condition ? 'ok' : 'FAIL';
  if (!condition) _failures++;
  stdout.writeln('  [$status] $name${detail.isEmpty ? '' : ' — $detail'}');
}

void main() {
  stdout.writeln('sitemap.dart');
  final origin = parseSiteOrigin('https://example.com/');
  final xml = buildSitemapXml(origin, [
    (path: '/docs/worlds/', lastModified: DateTime.utc(2026, 12, 15, 8, 30)),
    (path: '/docs/', lastModified: DateTime.utc(2026, 12, 14)),
    (path: '/docs/a&b/', lastModified: null),
  ]);

  check('starts with XML prolog', xml.startsWith('<?xml version="1.0" encoding="UTF-8"?>'));
  check(
    'declares Sitemaps 0.9 namespace',
    xml.contains('<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">'),
  );
  check(
    'orders /docs/ first and escapes special XML characters',
    xml.indexOf('<loc>https://example.com/docs/</loc>') <
            xml.indexOf('<loc>https://example.com/docs/a&amp;b/</loc>') &&
        xml.indexOf('<loc>https://example.com/docs/a&amp;b/</loc>') <
            xml.indexOf('<loc>https://example.com/docs/worlds/</loc>'),
  );
  check('formats UTC lastmod dates', xml.contains('<lastmod>2026-12-15</lastmod>') && xml.contains('<lastmod>2026-12-14</lastmod>'));

  for (final bad in [
    '',
    'ftp://example.com',
    'https://example.com/docs',
    'https://example.com?a=1',
    'https://user@example.com',
  ]) {
    var threw = false;
    try {
      parseSiteOrigin(bad);
    } on FormatException {
      threw = true;
    }
    check('rejects invalid site origin "$bad"', threw);
  }

  if (_failures > 0) exit(1);
}
