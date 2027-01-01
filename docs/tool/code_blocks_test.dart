// Regression test for code_blocks.dart. Runs with `dart run tool/code_blocks_test.dart`
// from docs/ — deliberately dependency-free (the docs package has no test
// runner) so it can run in CI before the docs build.
//
// Two invariants matter:
//   1. The renderer must not alter a code block's *text*. Highlighting may
//      add <span> wrappers, but stripping them must return the source text
//      exactly — a reader who copies code gets the original bytes.
//   2. The placeholder mechanism must round-trip: every block extracted is
//      restored, and nothing is left over or duplicated.
import 'dart:io';

import 'code_blocks.dart';

var _failures = 0;

void expect(String name, bool condition, [String detail = '']) {
  final status = condition ? 'ok' : 'FAIL';
  if (!condition) _failures++;
  stdout.writeln('  [$status] $name${detail.isEmpty ? '' : ' — $detail'}');
}

final _span = RegExp(r'</?span[^>]*>');

void main() {
  const dart =
      '<pre><code class="language-dart">final x = &lt;int&gt;{};\n'
      '  final y = 2;\n</code></pre>';
  const sh = '<pre><code class="language-sh">cd x\n</code></pre>';
  const json =
      '<pre><code class="language-json">{&quot;a&quot;: 1}\n</code></pre>';
  const text = '<pre><code class="language-text">a ──► b\n</code></pre>';
  const page = '<p>a</p>\n$dart\n<p>b</p>';

  stdout.writeln('protectCodeBlocks / restoreCodeBlocks');

  // Extraction: exactly one block, with highlight spans wrapping its text.
  final (:html, :blocks) = protectCodeBlocks(page);
  expect('extracts exactly one block', blocks.length == 1);
  expect(
    'block text is unchanged after stripping spans',
    blocks.first.replaceAll(_span, '') == dart,
    blocks.first,
  );
  expect(
    'block is highlighted',
    blocks.first.contains('<span class="tok-'),
    blocks.first,
  );
  expect(
    'opening tag is preserved',
    blocks.first.startsWith('<pre><code class="language-dart">'),
    blocks.first,
  );

  final placeholder = html.substring(
    '<p>a</p>\n'.length,
    html.length - '\n<p>b</p>'.length,
  );
  expect(
    'placeholder is a single line',
    !placeholder.contains('\n'),
    placeholder,
  );
  expect('placeholder hides the markup', !html.contains('<pre>'));

  final restored = restoreCodeBlocks(html, blocks);
  expect(
    'round-trips every placeholder',
    !restored.contains('devolve-code-block-'),
  );
  expect(
    'round-trips the page text',
    restored.replaceAll(_span, '') == page,
    restored,
  );

  // Positive control: if the placeholder pattern ever stops matching, the
  // round-trip above would still "pass" by never substituting. Fail loudly.
  final control = protectCodeBlocks('<pre><code>x</code></pre>');
  expect(
    'placeholder pattern matches a fresh placeholder',
    restoreCodeBlocks(control.html, const ['REPLACED']) == 'REPLACED',
    control.html,
  );

  // A pretty-printing renderer may break the placeholder across lines.
  final padded = html.replaceFirst(
    placeholder,
    placeholder.replaceFirst('-0', '-0\n            '),
  );
  expect('padded placeholder really differs', padded != html);
  expect(
    'restores a placeholder split by indentation',
    restoreCodeBlocks(padded, blocks).replaceAll(_span, '') == page,
  );

  // Multiple blocks keep their order and individual content.
  final multi = protectCodeBlocks('$sh\n$json\n$text');
  expect('keeps multiple blocks in order', multi.blocks.length == 3);
  expect('sh block intact', multi.blocks[0].replaceAll(_span, '') == sh);
  expect('json block intact (not highlighted)', multi.blocks[1] == json);
  expect('text block intact (not highlighted)', multi.blocks[2] == text);
  expect(
    'restores multiple blocks',
    restoreCodeBlocks(multi.html, multi.blocks).replaceAll(_span, '') ==
        '$sh\n$json\n$text',
  );

  // Highlighting can be disabled for byte-exact output.
  final plain = protectCodeBlocks(dart, highlight: false);
  expect(
    'highlight: false keeps the block byte-exact',
    plain.blocks.single == dart,
  );

  // Inline code and plain paragraphs are left alone.
  const inline = '<p>Use <code>WorldServer</code> here.</p>';
  final untouched = protectCodeBlocks(inline);
  expect(
    'ignores inline code',
    untouched.blocks.isEmpty && untouched.html == inline,
  );

  // The match is non-greedy: it cannot span two separate blocks.
  final split = protectCodeBlocks(
    '<pre><code>a</code></pre>\n<pre><code>b</code></pre>',
  );
  expect('does not match across blocks', split.blocks.length == 2);
  expect(
    'split blocks are exact',
    split.blocks[0] == '<pre><code>a</code></pre>' &&
        split.blocks[1] == '<pre><code>b</code></pre>',
  );

  // Text that merely resembles a placeholder is not rewritten.
  const lookalike = '<p>literally devolve-code-block-0 here</p>';
  expect(
    'ignores placeholder lookalikes',
    restoreCodeBlocks(lookalike, const ['<pre><code>x</code></pre>']) ==
        lookalike,
  );

  if (_failures > 0) {
    stderr.writeln('$_failures code block test(s) failed.');
    exit(1);
  }
  stdout.writeln('all code block tests passed.');
}
