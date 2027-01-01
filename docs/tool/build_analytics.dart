// Build the two standalone analytics pages without publishing the SDK docs.
// From docs/ run dart tool/build_analytics.dart <preview-directory>
import 'dart:convert';
import 'dart:io';

import 'package:markdown/markdown.dart' as md;

void main(List<String> args) {
  if (args.length != 1) {
    stderr.writeln('Usage: dart tool/build_analytics.dart <preview-directory>');
    exitCode = 64;
    return;
  }

  final root = File.fromUri(Platform.script).parent.parent;
  String read(String name) => File('${root.path}/$name').readAsStringSync();
  final output = Directory(args.single)..createSync(recursive: true);
  final dashboard = read(
    'analytics-preview.html',
  ).replaceFirst('href="analytics-plan.md"', 'href="plan.html"');
  final source = read('analytics-plan.md');
  final title = htmlEscape.convert(source.split('\n').first.substring(2));
  // Keep the links to repository files in the Markdown. The standalone
  // preview doesn't serve the SDK source tree.
  final body = source
      .substring(source.indexOf('\n## '))
      .replaceAllMapped(
        RegExp(r'\[([^\]]+)\]\(\.\./[^)]+\)'),
        (match) => match[1]!,
      );
  final toc = StringBuffer();
  final content = md
      .markdownToHtml(body, extensionSet: md.ExtensionSet.gitHubWeb)
      .replaceAllMapped(RegExp(r'<h([23]) id="([^"]+)">([^<]+)</h[23]>'), (m) {
        final level = m[1];
        toc.writeln('<a class="level-$level" href="#${m[2]}">${m[3]}</a>');
        if (level == '2' && m.start != 0) {
          return '<a class="back" href="#contents">↑ Contents</a>\n${m[0]}';
        }
        return m[0]!;
      });

  final logo = read(
    'public/devolve-logo-light.svg',
  ).replaceAll('#D9FF59', '#C8F042');
  final page =
      '''<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="dark">
<link rel="icon" href="data:,">
<title>$title · Devolve</title>
<style>
${read('styles/analytics-plan.css')}
</style>
</head>
<body>
<header><div class="wrap">$logo<a href="index.html">Dashboard →</a></div></header>
<main class="wrap">
  <div class="title"><h1>$title</h1><span>Draft, December 2026</span></div>
  <div class="layout">
    <nav id="contents" aria-label="Contents">
      <strong>Contents</strong>
      $toc
      <a class="dashboard" href="index.html">Sample dashboard →</a>
    </nav>
    <article>
      $content
      <a class="dashboard" href="index.html">Back to dashboard →</a>
    </article>
  </div>
</main>
</body>
</html>
''';
  File('${output.path}/plan.html').writeAsStringSync(page);
  File('${output.path}/index.html').writeAsStringSync(dashboard);
}
