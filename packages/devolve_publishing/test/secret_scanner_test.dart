import 'dart:convert';
import 'dart:typed_data';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:test/test.dart';

Uint8List _utf8(String s) => Uint8List.fromList(utf8.encode(s));

ReleaseFile _file(String path, String content) {
  final bytes = _utf8(content);
  return ReleaseFile(path, bytes.length, () async => bytes);
}

void main() {
  group('scanReleaseSecrets', () {
    test('allows clean browser builds and public JWKs', () {
      final findings = scanReleaseSecrets({
        'index.html': _utf8('<!doctype html><script src="app.js"></script>'),
        'app.js': _utf8('export const game = "chess"; console.log("ok");'),
        'jwks-public.json': _utf8(
          '{"kty":"EC","crv":"P-256","x":"aaaaaaaaaaaaaaaaaaaaaaaa","y":"bbbbbbbbbbbbbbbbbbbbbbbb"}',
        ),
        'atlas.png': Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A]),
      });
      expect(findings, isEmpty);
    });

    test(
      'detects PEM private keys, private JWKs, and provider tokens without leaking values',
      () {
        final fakeAws = 'AKIAIOSFODNN7EXAMPLE';
        final fakeOpenAi = 'sk-proj-${'a1B2c3D4e5' * 3}';
        final fakeAnthropic = 'sk-ant-api03-${'x9Y8z7W6v5' * 3}';
        final fakeStripe = 'sk_live_${'1234567890abcdefghij' * 2}';
        final fakeDb =
            'postgres://admin:supersecretpassword@db.internal:5432/prod';
        final fakeDevolve =
            'DEVOLVE_CREDENTIALS_KEY=YWJjZGVmZ2hpamtsbW5vcHFyc3R1dnd4eXo=';

        final findings = scanReleaseSecrets({
          'a.js': _utf8('line1\n-----BEGIN PRIVATE KEY-----\nabc'),
          'b.json': _utf8(
            '{"kty":"EC","crv":"P-256","d":"1234567890abcdef1234567890abcdef"}',
          ),
          'c.js': _utf8(
            'const aws = "$fakeAws";\n'
            'const oa = "$fakeOpenAi";\n'
            'const an = "$fakeAnthropic";\n'
            'const st = "$fakeStripe";\n'
            'const db = "$fakeDb";\n'
            '// $fakeDevolve\n',
          ),
        });

        final rules = findings.map((f) => f.rule).toSet();
        expect(
          rules,
          containsAll([
            'PEM private key',
            'private JWK key material',
            'AWS access key ID',
            'OpenAI API key',
            'Anthropic API key',
            'Stripe live secret key',
            'Database connection URL with credentials',
            'Devolve/ATProto server secret',
          ]),
        );

        final pemFinding = findings.firstWhere((f) => f.path == 'a.js');
        expect(pemFinding.line, 2);

        // Ensure error message never echoes any secret value.
        expect(
          () => assertNoReleaseSecrets({
            'c.js': _utf8('const k = "$fakeOpenAi";'),
          }),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('c.js:1 (OpenAI API key)'),
                isNot(contains(fakeOpenAi)),
              ),
            ),
          ),
        );
      },
    );

    test(
      'covers whole large binary and text files, including the final bytes',
      () {
        const oldLimit = 16 * 1024 * 1024;
        final bytes = Uint8List(oldLimit + 4096);
        const sample = 'AKIAIOSFODNN7EXAMPLE';
        final github = 'ghp_${'a' * 36}';
        bytes[0] = 0xff;
        bytes[1] = 0xfe;
        bytes[2] = 10;
        bytes.setAll(oldLimit - 3, _utf8(sample));
        bytes.setAll(bytes.length - github.length, _utf8(github));
        final findings = scanReleaseSecrets({
          'data.bin': bytes,
          'bundle.js': bytes,
        });
        expect(findings.map((f) => f.toString()), [
          'bundle.js:2 (AWS access key ID)',
          'bundle.js:2 (GitHub token)',
          'data.bin:2 (AWS access key ID)',
          'data.bin:2 (GitHub token)',
        ]);
      },
    );

    test(
      'checks embedded text in arbitrary binary formats and extensionless files',
      () {
        final secret = 'sk-proj-${'x' * 24}';
        final blob = Uint8List.fromList([0xff, 0, ..._utf8(secret), 0, 0xfe]);
        final files = {
          for (final name in ['worker.wasm', 'art.glb', 'data', 'image.png'])
            name: blob,
        };
        final findings = scanReleaseSecrets(files);
        expect(findings.map((f) => f.path), [
          'art.glb',
          'data',
          'image.png',
          'worker.wasm',
        ]);
        expect(findings.every((f) => f.rule == 'OpenAI API key'), isTrue);
        expect(findings.toString(), isNot(contains(secret)));
        expect(
          scanReleaseSecrets({'clean': Uint8List.sublistView(blob, 0, 5)}),
          isEmpty,
        );
      },
    );

    test(
      'keeps one finding per rule and correlates JWK fields within one file',
      () {
        final d = '"d": "${'a' * 32}"';
        const kty = '"kty": "RSA"';
        final finding = scanReleaseSecrets({
          'key.data': _utf8('\n$d\n${' ' * 100000}$kty\n$d'),
          'other.data': _utf8(d),
          'public.data': _utf8(kty),
        }).single;
        expect(finding.toString(), 'key.data:2 (private JWK key material)');
      },
    );

    test('recognizes long signed tokens and retains fixed-length boundaries', () {
      final ticket = 'pt_${'a' * 100000}.${'b' * 43}';
      final findings = scanReleaseSecrets({
        'assets': _utf8(
          [
            ticket,
            ticket,
            'github_pat_${'a' * 22}',
            'AIza${'z' * 35}',
            'xoxb-${'v' * 20}',
            'PDS_PLC_ROTATION_KEY_K256_PRIVATE_KEY_HEX\u00a0=\u2003"${'a' * 64}"',
          ].join('\n'),
        ),
      });
      expect(findings.map((f) => f.rule), [
        'Devolve/ATProto server secret',
        'Devolve signed session/ticket token',
        'GitHub token',
        'Google API key',
        'Slack token',
      ]);
      expect(
        scanReleaseSecrets({
          'data': _utf8(
            'prefixAKIAIOSFODNN7EXAMPLE AKIAIOSFODNN7EXAMPLE1 ghp_${'b' * 35} pt_incomplete',
          ),
        }),
        isEmpty,
      );
    });

    test(
      'inspectRelease scans local listing metadata before publishing',
      () async {
        final config = jsonEncode({
          'format': 1,
          'description': 'AKIAIOSFODNN7EXAMPLE',
        });
        await expectLater(
          inspectRelease([
            _file('devolve.json', config),
            _file('index.html', '<!doctype html>'),
          ]),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('devolve.json:1'),
                isNot(contains('AKIAIOSFODNN7EXAMPLE')),
              ),
            ),
          ),
        );
      },
    );

    test(
      'inspectRelease blocks a build containing a leaked key in JS',
      () async {
        final leaked = 'ghp_${'A1b2C3d4E5f6' * 3}';
        await expectLater(
          inspectRelease([
            _file(
              'index.html',
              '<!doctype html><script src="main.js"></script>',
            ),
            _file('main.js', 'const token = "$leaked";\n'),
          ]),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('main.js:1 (GitHub token)'),
                isNot(contains(leaked)),
              ),
            ),
          ),
        );
      },
    );
  });
}
