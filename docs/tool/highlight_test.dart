// Regression test for highlight.dart. Runs with `dart run tool/highlight_test.dart`
// from docs/ — dependency-free so it runs in CI alongside the docs build.
//
// The critical invariant: highlighting only WRAPS text. Stripping the spans
// must return the input byte-for-byte. If that holds, a tokenizer bug can at
// worst color something wrongly — it can never alter the code a reader copies.
import 'dart:io';

import 'highlight.dart';

var _failures = 0;

void expect(String name, bool condition, [String detail = '']) {
  final status = condition ? 'ok' : 'FAIL';
  if (!condition) _failures++;
  stdout.writeln('  [$status] $name${detail.isEmpty ? '' : ' — $detail'}');
}

final _span = RegExp(r'</?span[^>]*>');

void main() {
  stdout.writeln('highlightCode');

  void check(String name, String input, String lang) {
    final out = highlightCode(input, lang);
    expect(
      '$name: stripping spans restores input',
      out.replaceAll(_span, '') == input,
      out,
    );
    expect('$name: spans well-formed', _wellFormed(out), out);
  }

  // Round-trips on representative inputs for every language in the docs.
  check(
    'dart keywords',
    "final server = WorldServer(CounterAuthority());",
    'dart',
  );
  check('dart generics entity', 'final counters = &lt;int, int&gt;{};', 'dart');
  check('dart arrow', '@override void onReconnect(int slot) =&gt;', 'dart');
  check('dart comment', '// slot -&gt; count\nfinal x = 1;', 'dart');
  check('dart string with quote', "text('it&#39;s')", 'dart');
  check('dart interpolation', r"print('${e.key}: ${e.value}');", 'dart');
  check('dart cascade', 'world..a = 1..b = 2;', 'dart');
  check(
    'ts keywords',
    'const world = await Devolve.join({ url: playUrl });',
    'ts',
  );
  check('ts template literal', r'const s = `hello ${name}`;', 'ts');
  check('ts type', 'function f(x: number): Promise&lt;void&gt; {}', 'ts');
  check('sh', 'cd packages/devolve_core\ndart pub get\n', 'sh');
  check('sh comment', 'export FOO=bar # trailing\n', 'sh');
  check(
    'sh quoted path',
    "game='at://did:plc:aaa/gg.devolve.game.catalog/3k2'",
    'sh',
  );
  check('rust', 'let idx = (header.slot - 1) as usize;', 'rust');
  check(
    'c',
    'typedef struct {\n  uint32_t flags; // Offset 0\n} DevolveStepHeader;',
    'c',
  );
  check(
    'json untouched',
    '{&quot;format&quot;: 1, &quot;services&quot;: []}',
    'json',
  );
  check(
    'http untouched',
    'POST /ident/device-account\nContent-Type: application/json',
    'http',
  );
  check('text untouched', 'a ──► b ─┬──► c', 'text');
  check(
    'yaml',
    'image: devolve-appview\nports:\n  - &quot;127.0.0.1:8787:8787&quot;',
    'yaml',
  );
  check('empty', '', 'dart');
  check('only whitespace', '\n\n', 'dart');
  check('unterminated string', 'final s = &quot;abc', 'dart');
  check('unterminated block comment', '/* never closed', 'dart');

  // Behavioral checks: tokens are actually classified.
  final dart = highlightCode('final x = 1;', 'dart');
  expect(
    'dart: keyword span',
    dart.contains('<span class="tok-kw">final</span>'),
    dart,
  );
  expect(
    'dart: number span',
    dart.contains('<span class="tok-num">1</span>'),
    dart,
  );
  expect(
    'dart: punctuation span',
    dart.contains('<span class="tok-punct">;</span>'),
    dart,
  );

  final call = highlightCode('await server.start(port: 8790);', 'dart');
  expect(
    'call: function name span',
    call.contains('<span class="tok-fn">start</span>'),
    call,
  );

  final type = highlightCode('WorldServer s;', 'dart');
  expect(
    'type: capitalized identifier span',
    type.contains('<span class="tok-type">WorldServer</span>'),
    type,
  );

  // A keyword used as an object member is NOT a keyword.
  final member = highlightCode('obj.return;', 'ts');
  expect('member access not keyworded', !member.contains('tok-kw'), member);

  // Language aliases resolve.
  expect(
    'alias typescript->ts',
    highlightCode('const x = 1;', 'typescript').contains('tok-kw'),
  );
  expect(
    'alias bash->sh',
    highlightCode('export A=1', 'bash').contains('tok-kw'),
  );
  expect(
    'alias yml->yaml',
    highlightCode('on: push', 'yml').contains('tok-kw'),
  );
  expect(
    'unknown language left verbatim',
    highlightCode('const x = 1;', 'brainfuck') == 'const x = 1;',
  );
  expect(
    'empty language left verbatim',
    highlightCode('const x = 1;', '') == 'const x = 1;',
  );

  // YAML/JSON strings open with an HTML entity and must be treated as
  // strings, not split by the entity pass-through.
  final yamlAddr = highlightCode('- &quot;127.0.0.1:8787:8787&quot;', 'yaml');
  expect(
    'yaml quoted string is one string span',
    yamlAddr ==
        '- <span class="tok-str">&quot;127.0.0.1:8787:8787&quot;</span>',
    yamlAddr,
  );
  // Uppercase shell variables are not types.
  final shVar = highlightCode('export FOO=bar', 'sh');
  expect(
    'shell uppercase identifier is not a type',
    !shVar.contains('tok-type'),
    shVar,
  );

  // Entities are never split or altered.
  final entity = highlightCode('&lt;int&gt;', 'dart');
  expect(
    'entities preserved',
    entity.replaceAll(_span, '') == '&lt;int&gt;' &&
        !entity.contains('&lt;span'),
    entity,
  );

  // Highlighting must not introduce a newline (would shift layout).
  final multi = highlightCode('a\n  b\n', 'dart');
  expect(
    'line structure preserved',
    multi.replaceAll(_span, '').split('\n').length == 3,
  );

  if (_failures > 0) {
    stderr.writeln('$_failures highlight test(s) failed.');
    exit(1);
  }
  stdout.writeln('all highlight tests passed.');
}

/// Every opened span is closed, in order, and there is no nesting mistake.
bool _wellFormed(String html) {
  var depth = 0;
  for (final m in RegExp(r'<span[^>]*>|</span>').allMatches(html)) {
    if (m[0] == '</span>') {
      depth--;
      if (depth < 0) return false;
    } else {
      depth++;
    }
  }
  return depth == 0;
}
