import 'dart:io';

import 'package:jaspr/server.dart';
import 'package:markdown/markdown.dart' as md;

import '../../tool/build_files.dart';
import '../../tool/compile_js.dart';
import '../lib/docs_page.dart';
import 'agent_files.dart';
import 'check_spec.dart';
import 'code_blocks.dart';
import 'content_files.dart';
import 'frontmatter.dart';
import 'sitemap.dart';

const _redirects = <String, String>{
  '/docs/for-players': 'https://devolve.gg/players.html',
  '/docs/detailed-guide': '/docs/game-publishing/',
  '/docs/game-features': '/docs/#getting-started',
  '/docs/sample-installation': '/docs/',
  '/docs/identity-ladder': '/docs/accounts/',
  '/docs/where-accounts-live': '/docs/identity/',
  '/docs/concepts': '/docs/',
  '/docs/game': '/docs/',
  '/docs/how-it-works': '/docs/worlds/',
  '/docs/server': '/docs/multiplayer/',
  '/docs/getting-started': '/docs/relay/',
  '/docs/multiplayer-server': '/docs/relay/',
  '/docs/protocol': '/docs/player-content/',
  '/docs/protocol-clients': '/docs/player-content/',
  '/docs/api': '/docs/creating-worlds/#find-a-public-world',
  '/docs/joining-worlds': '/docs/creating-worlds/',
  '/docs/live-messaging': '/docs/relay/',
  '/docs/realtime-multiplayer': '/docs/relay/',
  '/docs/wasm-modules': '/docs/custom-wasm/',
  '/docs/physics-sessions': '/docs/realtime-physics/',
  '/docs/recipes/chat': '/docs/relay/',
  '/docs/recipes/put-my-game-online': '/docs/relay/',
  '/docs/recipes/shared-state': '/docs/updating-world-state/',
  '/docs/shared-state-sessions': '/docs/updating-world-state/',
  '/docs/recipes/bluesky-signin': '/docs/accounts/',
  '/docs/agent-design-mode': '/docs/player-agents/',
  '/docs/animation-workshop': '/docs/animations/',
};

Future<void> main(List<String> args) async {
  final docsRoot = File.fromUri(Platform.script).parent.parent;
  if (!checkSpec(docsRoot)) exit(1);
  var outPath = '${docsRoot.path}/dist';
  var rawSiteOrigin = Platform.environment['DOCS_SITE_ORIGIN'];
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--output' && i + 1 < args.length) {
      outPath = args[++i];
    } else if (args[i] == '--site-origin' && i + 1 < args.length) {
      rawSiteOrigin = args[++i];
    }
  }
  final siteOrigin = (rawSiteOrigin != null && rawSiteOrigin.trim().isNotEmpty)
      ? parseSiteOrigin(rawSiteOrigin)
      : null;
  final dist = Directory(outPath);
  if (dist.existsSync()) dist.deleteSync(recursive: true);
  dist.createSync(recursive: true);

  // 0. Regenerate llms.txt & llms-full.txt from current markdown sources
  generateAgentFiles(docsRoot);

  // 1. Compile docs client script
  final clientJs = '${dist.path}/docs.js';
  await dartCommand(docsRoot, [
    'compile',
    'js',
    '-O2',
    '--no-source-maps',
    '-o',
    clientJs,
    'web/docs.dart',
  ]);

  await File(
    '${docsRoot.parent.path}/LICENSE',
  ).copy('${dist.path}/license.txt');

  // 2. Copy static SDK docs assets & stylesheets
  for (final path in [
    'devolve-logo-light.svg',
    'favicon.svg',
    'fonts',
    'llms.txt',
    'llms-full.txt',
    'skill.md',
    'spec',
  ]) {
    final source = '${docsRoot.path}/public/$path';
    if (!FileSystemEntity.isDirectorySync(source) &&
        !File(source).existsSync()) {
      continue;
    }
    final entity = FileSystemEntity.isDirectorySync(source)
        ? Directory(source)
        : File(source);
    copyBuildEntry(entity, '${dist.path}/$path');
  }

  for (final css in ['docs.css', 'starlight.css']) {
    final f = File('${docsRoot.path}/styles/$css');
    if (f.existsSync()) copyBuildEntry(f, '${dist.path}/styles/$css');
  }

  Jaspr.initializeApp(useIsolates: false);
  final urls = <String>[];

  // Fenced code blocks are replaced with placeholders before Jaspr renders a
  // page, because the server renderer pretty-prints text nodes and would
  // otherwise indent every line of code. See code_blocks.dart.
  Future<void> writePage(
    String relPath,
    Component component, {
    List<String> codeBlocks = const [],
  }) async {
    final html = await renderComponent(component);
    final out = File('${dist.path}/$relPath');
    out.parent.createSync(recursive: true);
    out.writeAsStringSync(restoreCodeBlocks(html, codeBlocks));
    if (relPath == 'index.html') {
      urls.add('/');
    } else if (relPath.endsWith('/index.html')) {
      urls.add(
        '/${relPath.substring(0, relPath.length - 'index.html'.length)}',
      );
    }
  }

  // 3. Render all docs/content/**/*.md through Jaspr
  final docFilesBySlug = discoverContentFiles(docsRoot);
  final sitemapEntries = <SitemapEntry>[];

  for (final MapEntry(key: slug, value: file) in docFilesBySlug.entries) {
    final rawText = file.readAsStringSync();
    final (frontmatter, body) = parseFrontmatter(rawText);
    final (:html, :blocks) = protectCodeBlocks(
      md.markdownToHtml(body.trim(), extensionSet: md.ExtensionSet.gitHubWeb),
    );
    final currentPath = slug == 'index' ? '/docs/' : '/docs/$slug/';
    final title = (frontmatter['title'] as String?) ?? slug;
    final description =
        (frontmatter['description'] as String?) ?? 'Devolve SDK documentation.';

    await writePage(
      '${currentPath.substring(1)}index.html',
      DocsPage(
        title: title,
        description: description,
        currentPath: currentPath,
        htmlBody: html,
      ),
      codeBlocks: blocks,
    );
    sitemapEntries.add((
      path: currentPath,
      lastModified: file.lastModifiedSync(),
    ));
  }

  // 4. Write redirect pages (intentionally excluded from sitemap-docs.xml)
  for (final MapEntry(key: from, value: to) in _redirects.entries) {
    final clean = from.startsWith('/') ? from.substring(1) : from;
    await writePage('$clean/index.html', _RedirectPage(target: to));
  }

  // 5. Write docs sitemap when --site-origin / DOCS_SITE_ORIGIN is set
  if (siteOrigin != null) {
    File('${dist.path}/sitemap-docs.xml').writeAsStringSync(
      buildSitemapXml(siteOrigin, sitemapEntries),
    );
  }

  stdout.writeln(
    'SDK docs build complete: ${urls.length} pages written to ${dist.path}'
    '${siteOrigin != null ? ' (plus sitemap-docs.xml for $siteOrigin)' : ''}.',
  );
}

class _RedirectPage extends StatelessComponent {
  const _RedirectPage({required this.target});
  final String target;

  @override
  Iterable<Component> build(BuildContext context) sync* {
    yield Document(
      title: 'Redirecting…',
      head: [
        meta(httpEquiv: 'refresh', content: '0; url=$target'),
        link(rel: 'canonical', href: target),
      ],
      body: p([
        text('Redirecting to '),
        a(href: target, [text(target)]),
        text('…'),
      ]),
    );
  }
}
