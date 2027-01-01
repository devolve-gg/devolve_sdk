import 'dart:io';

/// Maps each published documentation slug (e.g. `index`, `worlds`) to its
/// Markdown file under `docs/content/**`, skipping any `_`-prefixed draft
/// directories or files (such as `docs/content/_self-hosting/`).
/// Fails if two published subfolders define the same slug.
Map<String, File> discoverContentFiles(Directory docsRoot) {
  final contentDir = Directory('${docsRoot.path}/content');
  final rootSegments = contentDir.uri.pathSegments
      .where((s) => s.isNotEmpty)
      .length;
  final files =
      contentDir
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) {
            if (!f.path.endsWith('.md')) return false;
            final rel = f.uri.pathSegments
                .where((s) => s.isNotEmpty)
                .skip(rootSegments);
            return !rel.any((segment) => segment.startsWith('_'));
          })
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));

  final bySlug = <String, File>{};
  for (final file in files) {
    final filename = file.uri.pathSegments.last;
    final slug = filename.substring(0, filename.length - '.md'.length);
    final existing = bySlug[slug];
    if (existing != null) {
      throw StateError(
        'Duplicate docs slug "$slug": ${existing.path} and ${file.path}',
      );
    }
    bySlug[slug] = file;
  }
  return bySlug;
}
