import 'dart:convert';
import 'dart:typed_data';

/// A high-confidence credential or secret detected inside a release build.
///
/// Intentionally omits the matched secret text so findings are safe to display
/// in CLI output, browser UIs, and CI logs.
final class SecretFinding {
  const SecretFinding({required this.path, required this.rule, this.line});

  final String path;
  final String rule;
  final int? line;

  @override
  String toString() => line == null ? '$path ($rule)' : '$path:$line ($rule)';
}

final _sensitiveFilename = RegExp(
  r'(^|/)(?:id_rsa|id_ed25519|id_ecdsa|credentials\.json|service[-_]?account[^/]*\.json|jwk[s]?\.json)$|\.(?:pem|key|p12|pfx|env)$',
  caseSensitive: false,
);

// All credential markers are ASCII. Match directly against the release bytes
// so binary content needs neither decoding nor a second, file-sized buffer.
enum _Rule {
  pem('PEM private key', [
    '-----BEGIN PRIVATE KEY-----',
    '-----BEGIN RSA PRIVATE KEY-----',
    '-----BEGIN EC PRIVATE KEY-----',
    '-----BEGIN DSA PRIVATE KEY-----',
    '-----BEGIN OPENSSH PRIVATE KEY-----',
    '-----BEGIN PGP PRIVATE KEY-----',
    '-----BEGIN ENCRYPTED PRIVATE KEY-----',
  ]),
  server('Devolve/ATProto server secret', [
    'DEVOLVE_CREDENTIALS_KEY',
    'OAUTH_CLIENT_JWKS_JSON',
    'PDS_ADMIN_PASSWORD',
    'PDS_JWT_SECRET',
    'PDS_PLC_ROTATION_KEY',
    'PDS_PLC_ROTATION_KEY_K256_PRIVATE_KEY_HEX',
    'WORKER_EXECUTOR_TOKEN',
    'WORKER_SESSION_KEY',
    'ASSET_SIGNING_KEY',
    'PLAY_TICKET_SECRET',
    'REALTIME_NODE_SECRET',
  ]),
  session('Devolve signed session/ticket token', ['gs_', 'pt_']),
  aws('AWS access key ID', ['AKIA', 'ASIA']),
  github('GitHub token', [
    'ghp_',
    'gho_',
    'ghu_',
    'ghs_',
    'ghr_',
    'github_pat_',
  ]),
  anthropic('Anthropic API key', ['sk-ant-api03-', 'sk-ant-admin01-']),
  openai('OpenAI API key', ['sk-proj-', 'sk-svcacct-']),
  google('Google API key', ['AIza']),
  stripe('Stripe live secret key', ['sk_live_', 'rk_live_']),
  slack('Slack token', ['xoxb-', 'xoxa-', 'xoxp-', 'xoxr-', 'xoxs-']),
  database('Database connection URL with credentials', [
    'postgres://',
    'postgresql://',
    'mysql://',
    'mongodb://',
    'mongodb+srv://',
    'redis://',
  ]),
  jwkType('JWK key type', ['"kty"']),
  jwkPrivate('private JWK key material', ['"d"']);

  const _Rule(this.label, this.prefixes);
  final String label;
  final List<String> prefixes;
}

// One lookup per byte, independent of file size and number of rules. Only the
// pairs that start a marker need a list of candidates.
typedef _Marker = (_Rule, String);
final _markers = () {
  final table = List<List<_Marker>?>.filled(1 << 16, null);
  for (final rule in _Rule.values) {
    for (final prefix in rule.prefixes) {
      final pair = prefix.codeUnitAt(0) << 8 | prefix.codeUnitAt(1);
      (table[pair] ??= []).add((rule, prefix));
    }
  }
  return table;
}();

extension on String {
  int get ascii => codeUnitAt(0);
}

bool _digit(int c) => c >= '0'.ascii && c <= '9'.ascii;
bool _upper(int c) => c >= 'A'.ascii && c <= 'Z'.ascii;
bool _alnum(int c) =>
    _digit(c) || _upper(c) || (c >= 'a'.ascii && c <= 'z'.ascii);
bool _word(int c) => _alnum(c) || c == '_'.ascii;
bool _base64Url(int c) => _word(c) || c == '-'.ascii;

class _FileScan {
  _FileScan(this.bytes);
  final Uint8List bytes;
  int _sessionEnd = 0;

  int _at(int i) => i < bytes.length ? bytes[i] : -1;

  bool _startsWith(int start, String text) {
    if (start + text.length > bytes.length) return false;
    for (var i = 0; i < text.length; i++) {
      if (bytes[start + i] != text.codeUnitAt(i)) return false;
    }
    return true;
  }

  int _spaceWidth(int i) {
    final c = _at(i);
    if (c == 32 || (c >= 9 && c <= 13)) return 1;
    // Unicode whitespace in text assignments occupies two or three UTF-8
    // bytes. Decode only that character, never the surrounding binary data.
    if (c < 0xc2 || c >= 0xf0) return 0;
    final width = c < 0xe0 ? 2 : 3;
    if (i + width > bytes.length) return 0;
    final char = utf8.decode(
      Uint8List.sublistView(bytes, i, i + width),
      allowMalformed: true,
    );
    return char.trim().isEmpty ? width : 0;
  }

  int _skipSpace(int i) {
    while (true) {
      final width = _spaceWidth(i);
      if (width == 0) return i;
      i += width;
    }
  }

  bool _token(
    int i,
    int length,
    bool Function(int) allowed, {
    bool exact = false,
  }) {
    final end = i + length;
    if (end > bytes.length) return false;
    while (i < end) {
      if (!allowed(bytes[i++])) return false;
    }
    // Preserve the trailing word boundary, even for tokens containing '-'.
    while (_word(bytes[i - 1]) == _word(_at(i))) {
      if (exact || !allowed(_at(i))) return false;
      i++;
    }
    return true;
  }

  bool _session(int start) {
    // A later prefix inside the same base64url run would reach the same
    // separator with a shorter payload. Never rescan that run.
    if (start < _sessionEnd) return false;
    var end = start;
    while (_base64Url(_at(end))) {
      end++;
    }
    _sessionEnd = end;
    return end - start >= 24 &&
        _at(end) == '.'.ascii &&
        _token(end + 1, 32, _base64Url);
  }

  bool _database(int start) {
    bool field(int index) {
      final c = _at(index);
      return c > 0 &&
          c != '/'.ascii &&
          c != '@'.ascii &&
          _spaceWidth(index) == 0;
    }

    var i = start;
    while (field(i) && bytes[i] != ':'.ascii) {
      i++;
    }
    if (i == start || _at(i) != ':'.ascii) return false;
    final password = ++i;
    while (field(i)) {
      i++;
    }
    return i > password && _at(i) == '@'.ascii;
  }

  bool _assignment(_Rule rule, int start) {
    var i = _skipSpace(start);
    final server = rule == _Rule.server;
    if (_at(i) != ':'.ascii && !(server && _at(i) == '='.ascii)) return false;
    i = _skipSpace(i + 1);
    if (server) {
      if (_at(i) == '"'.ascii || _at(i) == "'".ascii) i++;
      for (var j = 0; j < 16; j++) {
        final c = _at(i + j);
        if (!_base64Url(c) &&
            c != '+'.ascii &&
            c != '/'.ascii &&
            c != '='.ascii) {
          return false;
        }
      }
      return true;
    }
    if (_at(i) != '"'.ascii) return false;
    i++;
    if (rule == _Rule.jwkType) {
      return _startsWith(i, 'EC"') || _startsWith(i, 'RSA"');
    }
    final value = i;
    while (_base64Url(_at(i))) {
      i++;
    }
    return i - value >= 20 && _at(i) == '"'.ascii;
  }

  bool _matches(_Rule rule, String marker, int i) => switch (rule) {
    _Rule.pem => true,
    _Rule.server || _Rule.jwkType || _Rule.jwkPrivate => _assignment(rule, i),
    _Rule.session => _session(i),
    _Rule.aws => _token(i, 16, (c) => _upper(c) || _digit(c), exact: true),
    _Rule.github =>
      marker == 'github_pat_'
          ? _token(i, 22, _word)
          : _token(i, 36, _alnum, exact: true),
    _Rule.anthropic || _Rule.openai => _token(i, 20, _base64Url),
    _Rule.google => _token(i, 35, _base64Url, exact: true),
    _Rule.stripe => _token(i, 20, _alnum),
    _Rule.slack => _token(i, 20, (c) => _alnum(c) || c == '-'.ascii),
    _Rule.database => _database(i),
  };

  void scan(String path, List<SecretFinding> findings) {
    final lines = <_Rule, int>{};
    var line = 1;
    for (var i = 0; i + 1 < bytes.length; i++) {
      final first = bytes[i];
      if (first == 10) line++;
      final candidates = _markers[first << 8 | bytes[i + 1]];
      if (candidates == null ||
          (i > 0 && _word(first) && _word(bytes[i - 1]))) {
        continue;
      }
      for (final (rule, marker) in candidates) {
        if (!lines.containsKey(rule) &&
            _startsWith(i, marker) &&
            _matches(rule, marker, i + marker.length)) {
          lines[rule] = line;
        }
      }
    }
    for (final rule in _Rule.values) {
      if (rule == _Rule.jwkType) continue;
      if (rule == _Rule.jwkPrivate && !lines.containsKey(_Rule.jwkType)) {
        continue;
      }
      final found = lines[rule];
      if (found != null) {
        findings.add(SecretFinding(path: path, rule: rule.label, line: found));
      }
    }
  }
}

/// Check every release file locally for recognizable credentials in its raw
/// bytes, including uncompressed strings embedded in binary assets.
List<SecretFinding> scanReleaseSecrets(Map<String, Uint8List> files) {
  final findings = <SecretFinding>[];
  for (final path in files.keys.toList()..sort()) {
    if (_sensitiveFilename.hasMatch(path)) {
      findings.add(
        SecretFinding(path: path, rule: 'sensitive credential file'),
      );
    }
    _FileScan(files[path]!).scan(path, findings);
  }
  return findings;
}

/// Throws a [FormatException] if [scanReleaseSecrets] detects any credentials.
void assertNoReleaseSecrets(Map<String, Uint8List> files) {
  final findings = scanReleaseSecrets(files);
  if (findings.isEmpty) return;
  final preview = findings.take(5).map((f) => f.toString()).join(', ');
  final extra = findings.length > 5 ? ' (+${findings.length - 5} more)' : '';
  throw FormatException(
    'Potential secret detected in release: $preview$extra. '
    'Remove credentials before publishing.',
  );
}
