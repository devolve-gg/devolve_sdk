/// Fenced code blocks must reach the browser byte-for-byte.
///
/// The docs body is rendered with Jaspr's server renderer, which pretty-
/// prints the DOM: every newline in a text node is followed by the element's
/// indent. `package:markdown` emits `<pre><code>…</code></pre>`, and Jaspr
/// only exempts `pre` and `span` children from that indentation, so the code
/// text (a child of `code`) gets padded with the page indent. That leaves
/// every block with a flush first line, an indented gutter after it, and
/// inconsistent indentation for ASCII diagrams and nested code.
///
/// Before the body is handed to Jaspr, [protectCodeBlocks] swaps each block
/// for an opaque placeholder that contains no newlines; [restoreCodeBlocks]
/// puts the original HTML back after rendering.
///
/// While a block is in hand, its body is also passed through the build-time
/// highlighter (`highlight.dart`), so the spans never pass through the
/// renderer either.
library;

import 'highlight.dart';

/// Matches a fenced code block as emitted by `package:markdown`:
/// `<pre><code class="language-x">…</code></pre>`, with the body already
/// HTML-escaped by the markdown renderer.
final _codeBlock = RegExp(r'<pre><code([^>]*)>([\s\S]*?)</code></pre>');

/// Extracts the `language-…` info string from the `<code>` attributes.
final _language = RegExp(r'language-([\w-]+)');

/// Placeholder text is chosen so that it can never collide with page
/// content: private-use code points wrapped around a numbered token.
const _start = '\u{E000}';
const _end = '\u{E001}';
const _token = 'devolve-code-block-';

/// Jaspr may split the placeholder across an indented line break, so the
/// lookup tolerates whitespace before the closing delimiter. Built from the
/// real characters (not `\u{...}` escapes, which Dart's RegExp does not
/// understand inside raw strings).
final _placeholder = RegExp('$_start$_token(\\d+)\\s*$_end');

/// Replaces every fenced code block in [html] with a single-line placeholder.
/// Returns the placeholder HTML and the list of original blocks, in order.
///
/// With [highlight] enabled (the default), each block's body is wrapped in
/// highlight spans first. This only ever adds `<span>` wrappers; the visible
/// text is unchanged.
({String html, List<String> blocks}) protectCodeBlocks(
  String html, {
  bool highlight = true,
}) {
  final blocks = <String>[];
  final protected = html.replaceAllMapped(_codeBlock, (match) {
    final attrs = match[1]!;
    final body = match[2]!;
    final lang = _language.firstMatch(attrs)?.group(1) ?? '';
    final highlighted = highlight ? highlightCode(body, lang) : body;
    blocks.add('<pre><code$attrs>$highlighted</code></pre>');
    return '$_start$_token${blocks.length - 1}$_end';
  });
  return (html: protected, blocks: blocks);
}

/// Restores the placeholders produced by [protectCodeBlocks].
///
/// Any placeholder that cannot be resolved is left untouched rather than
/// silently dropped, so a mismatch is visible in the output instead of
/// erasing a code block.
String restoreCodeBlocks(String html, List<String> blocks) {
  if (blocks.isEmpty) return html;
  return html.replaceAllMapped(_placeholder, (match) {
    final index = int.parse(match[1]!);
    return index < blocks.length ? blocks[index] : match[0]!;
  });
}
