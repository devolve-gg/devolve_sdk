/// Sitemaps 0.9 XML builder for static SDK documentation builds.
library;

typedef SitemapEntry = ({String path, DateTime? lastModified});

String _xmlEscape(String value) => value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');

String _isoDate(DateTime time) {
  final utc = time.toUtc();
  final y = utc.year.toString().padLeft(4, '0');
  final m = utc.month.toString().padLeft(2, '0');
  final d = utc.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

/// Validates and normalizes a site origin (`http://` or `https://`, no path/query).
Uri parseSiteOrigin(String raw) {
  final trimmed = raw.trim().replaceFirst(RegExp(r'/+$'), '');
  final uri = Uri.tryParse(trimmed);
  if (uri == null ||
      !(uri.isScheme('https') || uri.isScheme('http')) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.path.isNotEmpty) {
    throw FormatException(
      'Invalid site origin "$raw". Expected an http(s) origin such as https://example.com.',
    );
  }
  return uri;
}

/// Generates a deterministic Sitemaps 0.9 `<urlset>` document for [entries].
String buildSitemapXml(Uri siteOrigin, Iterable<SitemapEntry> entries) {
  final origin = parseSiteOrigin(siteOrigin.toString()).toString();
  final sorted = entries.toList()
    ..sort((a, b) {
      if (a.path == '/docs/' && b.path != '/docs/') return -1;
      if (b.path == '/docs/' && a.path != '/docs/') return 1;
      return a.path.compareTo(b.path);
    });

  final buf = StringBuffer()
    ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
    ..writeln('<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">');
  for (final entry in sorted) {
    final normalizedPath = entry.path.startsWith('/')
        ? entry.path
        : '/${entry.path}';
    buf.writeln('  <url>');
    buf.writeln('    <loc>${_xmlEscape('$origin$normalizedPath')}</loc>');
    final mod = entry.lastModified;
    if (mod != null) {
      buf.writeln('    <lastmod>${_isoDate(mod)}</lastmod>');
    }
    buf.writeln('  </url>');
  }
  buf.writeln('</urlset>');
  return buf.toString();
}
