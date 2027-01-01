import 'dart:io';

import '../lib/navigation.dart';
import 'content_files.dart';
import 'frontmatter.dart';

void generateAgentFiles(Directory docsRoot) {
  final contentBySlug = discoverContentFiles(docsRoot);
  final index = StringBuffer('''# Devolve SDK

A game is a publisher-owned catalog and its releases. A World is a shareable destination within a game. Its address identifies a `gg.devolve.world` record. The game manages live and persisted state separately.

Coding agents building or publishing a game can start with the [agent guide](/skill.md).
''');
  final articles = <(String, String)>[];
  void addLink(GuideLink link) {
    final uri = Uri.parse(link.href);
    final entry = '- [${link.label}](${link.href})';
    if (uri.hasFragment) {
      index.writeln(entry);
      return;
    }
    final slug = uri.path == '/docs/' ? 'index' : uri.pathSegments[1];
    final file = contentBySlug[slug];
    if (file == null) {
      throw StateError('Missing docs markdown file for slug "$slug"');
    }
    final (metadata, body) = parseFrontmatter(file.readAsStringSync());
    index.writeln('$entry — ${metadata['description']}');
    articles.add((metadata['title'] as String? ?? slug, body.trim()));
  }

  for (final section in docsSections) {
    index.write('\n## ${section.label}\n\n');
    for (final link in [...section.links, ...section.related]) {
      addLink(link);
    }
  }
  index.write('''

## Machine-readable specs

- [sessions-protocol.json](/spec/sessions-protocol.json) describes game frame payloads, close codes, and the guest ABI.
- [session-authority.md](/spec/session-authority.md) documents `WorldAuthority` and `WorldSink`.
- [Full documentation](/llms-full.txt) contains the guides in a single Markdown file.
''');

  articles.add((
    'WorldAuthority interface contract (spec)',
    File(
      '${docsRoot.path}/public/spec/session-authority.md',
    ).readAsStringSync(),
  ));
  final full = StringBuffer('''# Devolve SDK — full documentation

> Single-file export of the Devolve SDK docs for text models.
> Source of truth: the Devolve SDK repository (docs/content/, packages/, apps/).

## Contents

''');
  for (final (index, (title, _)) in articles.indexed) {
    full.writeln('${index + 1}. $title');
  }
  full.write('\n---\n\n');
  for (final (title, body) in articles) {
    full.write('# $title\n\n$body\n\n---\n\n');
  }

  File('${docsRoot.path}/public/llms.txt').writeAsStringSync(index.toString());
  File(
    '${docsRoot.path}/public/llms-full.txt',
  ).writeAsStringSync(full.toString().trimRight() + '\n');
}
