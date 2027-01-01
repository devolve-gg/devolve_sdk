/// Build-time syntax highlighting for fenced code blocks.
///
/// Produces `<span class="tok-…">` wrappers around tokens so the docs
/// stylesheet can color them. Runs at build time: no client-side script, and
/// the result is verifiable — [highlightCode] must only ever *wrap* text, so
/// stripping its spans returns the input exactly (see the test).
///
/// The input is already HTML-escaped (as emitted by `package:markdown`), so
/// this works on entities like `&lt;` and `&quot;` rather than raw characters,
/// and never re-escapes or un-escapes anything.
library;

const _keywords = <String, Set<String>>{
  'dart': {
    'abstract',
    'as',
    'assert',
    'async',
    'await',
    'base',
    'break',
    'case',
    'catch',
    'class',
    'const',
    'continue',
    'covariant',
    'default',
    'deferred',
    'do',
    'dynamic',
    'else',
    'enum',
    'export',
    'extends',
    'extension',
    'external',
    'factory',
    'false',
    'final',
    'finally',
    'for',
    'Function',
    'get',
    'hide',
    'if',
    'implements',
    'import',
    'in',
    'interface',
    'is',
    'late',
    'library',
    'mixin',
    'new',
    'null',
    'on',
    'operator',
    'part',
    'required',
    'rethrow',
    'return',
    'sealed',
    'set',
    'show',
    'static',
    'super',
    'switch',
    'sync',
    'this',
    'throw',
    'true',
    'try',
    'typedef',
    'var',
    'void',
    'when',
    'while',
    'with',
    'yield',
  },
  'ts': {
    'abstract',
    'any',
    'as',
    'async',
    'await',
    'boolean',
    'break',
    'case',
    'catch',
    'class',
    'const',
    'continue',
    'debugger',
    'declare',
    'default',
    'delete',
    'do',
    'else',
    'enum',
    'export',
    'extends',
    'false',
    'finally',
    'for',
    'from',
    'function',
    'get',
    'if',
    'implements',
    'import',
    'in',
    'infer',
    'instanceof',
    'interface',
    'is',
    'keyof',
    'let',
    'module',
    'namespace',
    'never',
    'new',
    'null',
    'number',
    'object',
    'of',
    'private',
    'protected',
    'public',
    'readonly',
    'return',
    'satisfies',
    'set',
    'static',
    'string',
    'super',
    'switch',
    'symbol',
    'this',
    'throw',
    'true',
    'try',
    'type',
    'typeof',
    'undefined',
    'unique',
    'unknown',
    'var',
    'void',
    'while',
    'with',
    'yield',
  },
  'js': {
    'async',
    'await',
    'break',
    'case',
    'catch',
    'class',
    'const',
    'continue',
    'debugger',
    'default',
    'delete',
    'do',
    'else',
    'export',
    'extends',
    'false',
    'finally',
    'for',
    'from',
    'function',
    'get',
    'if',
    'import',
    'in',
    'instanceof',
    'let',
    'new',
    'null',
    'of',
    'return',
    'set',
    'static',
    'super',
    'switch',
    'this',
    'throw',
    'true',
    'try',
    'typeof',
    'undefined',
    'var',
    'void',
    'while',
    'with',
    'yield',
  },
  'sh': {
    'case',
    'do',
    'done',
    'elif',
    'else',
    'esac',
    'fi',
    'for',
    'function',
    'if',
    'in',
    'then',
    'until',
    'while',
    'export',
    'local',
    'return',
    'set',
    'unset',
    'cd',
    'echo',
    'exit',
  },
  'rust': {
    'as',
    'async',
    'await',
    'break',
    'const',
    'continue',
    'crate',
    'dyn',
    'else',
    'enum',
    'extern',
    'false',
    'fn',
    'for',
    'if',
    'impl',
    'in',
    'let',
    'loop',
    'match',
    'mod',
    'move',
    'mut',
    'pub',
    'ref',
    'return',
    'self',
    'Self',
    'static',
    'struct',
    'super',
    'trait',
    'true',
    'type',
    'unsafe',
    'use',
    'where',
    'while',
  },
  'c': {
    'auto',
    'break',
    'case',
    'char',
    'const',
    'continue',
    'default',
    'do',
    'double',
    'else',
    'enum',
    'extern',
    'float',
    'for',
    'goto',
    'if',
    'inline',
    'int',
    'long',
    'register',
    'restrict',
    'return',
    'short',
    'signed',
    'sizeof',
    'static',
    'struct',
    'switch',
    'typedef',
    'union',
    'unsigned',
    'void',
    'volatile',
    'while',
    'uint8_t',
    'uint16_t',
    'uint32_t',
    'uint64_t',
  },
  'yaml': {'true', 'false', 'null', 'yes', 'no', 'on', 'off'},
};

/// Languages whose comments start with `//` and run to end of line.
const _slashSlashComments = {'dart', 'ts', 'js', 'rust', 'c'};

/// Languages where a capitalized identifier conventionally names a type.
const _capitalizedTypes = {'dart', 'ts', 'js', 'rust', 'c'};

/// Languages where an identifier followed by `(` is a function call.
const _callFunctions = {'dart', 'ts', 'js', 'rust', 'c', 'sh'};

/// Maps the `language-…` info string from the fence to a grammar key.
String? normalizeLanguage(String lang) {
  switch (lang.toLowerCase()) {
    case 'typescript':
      return 'ts';
    case 'javascript':
      return 'js';
    case 'bash':
    case 'shell':
    case 'zsh':
    case 'console':
      return 'sh';
    case 'yml':
      return 'yaml';
    case '':
      return null;
    default:
      return lang.toLowerCase();
  }
}

/// Wraps tokens in [escapedHtml] with highlight spans.
///
/// [escapedHtml] is the already-escaped body of a `<pre><code>` block (it may
/// contain `&lt;`, `&gt;`, `&amp;`, `&quot;`). Returns HTML whose visible text
/// is identical to the input.
String highlightCode(String escapedHtml, String lang) {
  final grammar = normalizeLanguage(lang);
  // Plain text, HTTP, JSON, and unknown languages: nothing to tokenize
  // meaningfully without risking wrong output, so leave them verbatim.
  if (grammar == null || !_keywords.containsKey(grammar)) return escapedHtml;

  final out = StringBuffer();
  // Walk the string by code units, but treat HTML entities as opaque single
  // tokens so that e.g. `&quot;` inside a string is preserved as-is.
  var i = 0;
  final s = escapedHtml;
  final keywords = _keywords[grammar]!;

  void emit(String cls, String text) {
    out.write('<span class="tok-$cls">$text</span>');
  }

  while (i < s.length) {
    final rest = s.substring(i);

    // String literals: "...", '...', `...`. Because the body is already
    // HTML-escaped, JSON/YAML/TS double-quoted strings begin with the
    // entity `&quot;` — check for that *before* the generic entity pass-
    // through so quoted strings are recognized as strings.
    final quotedEntity = rest.startsWith('&quot;');
    final ch = s[i];
    if (quotedEntity || ch == "'" || ch == '`' || ch == '"') {
      final quote = quotedEntity ? '&quot;' : ch;
      var j = i + quote.length;
      while (j < s.length) {
        if (s.startsWith(quote, j)) {
          j += quote.length;
          break;
        }
        // Backslash escapes the next character (not an entity).
        if (s[j] == r'\' && j + 1 < s.length) {
          j += 2;
          continue;
        }
        if (s[j] == '\n') break; // unterminated: stop at end of line
        j++;
      }
      emit('str', s.substring(i, j));
      i = j;
      continue;
    }

    // HTML entity: pass through unchanged.
    final entity = RegExp(r'^&[a-zA-Z#0-9]+;').firstMatch(rest);
    if (entity != null) {
      out.write(entity[0]);
      i += entity[0]!.length;
      continue;
    }

    // Line comment.
    if (_slashSlashComments.contains(grammar) && rest.startsWith('//')) {
      final end = s.indexOf('\n', i);
      final stop = end == -1 ? s.length : end;
      emit('cmt', s.substring(i, stop));
      i = stop;
      continue;
    }
    // Shell comment.
    if (grammar == 'sh' && rest.startsWith('#')) {
      final end = s.indexOf('\n', i);
      final stop = end == -1 ? s.length : end;
      emit('cmt', s.substring(i, stop));
      i = stop;
      continue;
    }
    // Hash-style comments in yaml.
    if (grammar == 'yaml' && rest.startsWith('#')) {
      final end = s.indexOf('\n', i);
      final stop = end == -1 ? s.length : end;
      emit('cmt', s.substring(i, stop));
      i = stop;
      continue;
    }

    // Block comment /* … */ (not for shell/yaml).
    if (_slashSlashComments.contains(grammar) && rest.startsWith('/*')) {
      final end = s.indexOf('*/', i + 2);
      final stop = end == -1 ? s.length : end + 2;
      emit('cmt', s.substring(i, stop));
      i = stop;
      continue;
    }

    // Numbers.
    final number = RegExp(
      r'^0[xX][0-9a-fA-F_]+|^\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d+)?[a-zA-Z]*',
    ).firstMatch(rest);
    if (number != null && _isBoundary(s, i)) {
      emit('num', number[0]!);
      i += number[0]!.length;
      continue;
    }

    // Identifiers / keywords.
    final ident = RegExp(r'^[A-Za-z_$][A-Za-z0-9_$]*').firstMatch(rest);
    if (ident != null) {
      final word = ident[0]!;
      final next = i + word.length;
      final prevIsWord = i > 0 && _isIdentChar(s[i - 1]);
      // A keyword directly after `.` is a member name (`obj.return`), not a
      // keyword. A keyword directly *before* `.` (`await.x`) stays unusual.
      final afterDot = i > 0 && s[i - 1] == '.';
      final nextChar = next < s.length ? s[next] : '';
      final isKeyword = !prevIsWord && !afterDot && keywords.contains(word);
      if (isKeyword) {
        emit('kw', word);
      } else if (!prevIsWord &&
          _callFunctions.contains(grammar) &&
          nextChar == '(') {
        // Method calls (`server.start(`) count; a lone `(` after a keyword
        // was already handled above.
        emit('fn', word);
      } else if (!afterDot &&
          !prevIsWord &&
          _capitalizedTypes.contains(grammar) &&
          _isTypeLike(word)) {
        emit('type', word);
      } else {
        out.write(word);
      }
      i = next;
      continue;
    }

    // Punctuation.
    if (_punctuation.contains(ch)) {
      emit('punct', ch);
      i++;
      continue;
    }

    // Anything else (whitespace, operators, etc.) passes through.
    out.write(ch);
    i++;
  }
  return out.toString();
}

const _punctuation = '{}()[];,:';

bool _isIdentChar(String c) => RegExp(r'[A-Za-z0-9_$]').hasMatch(c);

bool _isBoundary(String s, int i) => i == 0 || !_isIdentChar(s[i - 1]);

/// Capitalized identifiers read as types (Dart/TS/Rust/C conventions).
bool _isTypeLike(String word) =>
    word.isNotEmpty && RegExp(r'^[A-Z]').hasMatch(word) && word != '_';
