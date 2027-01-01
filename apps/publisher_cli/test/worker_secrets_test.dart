import 'dart:convert';

import 'package:devolve_oauth/devolve_oauth.dart' show OAuthLoopback;
import 'package:devolve_publisher_cli/src/worker_secrets.dart';
import 'package:devolve_publishing/devolve_publishing.dart'
    show hashSecret, PublishingException;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  test(
    'invalid daily limits fail before authorization or prompting for a key',
    () async {
      final client = MockClient((_) => fail('unexpected request'));
      addTearDown(client.close);
      for (final limit in ['0', '-1', '86401', '1.5', 'invalid']) {
        await expectLater(
          manageWorkerSecret(
            client: client,
            host: Uri.parse('https://publisher.example.org'),
            publisher: 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa',
            game: '3k2a222222222',
            action: 'set',
            name: 'provider',
            dailyLimit: limit,
            read: (_, _, _) => fail('unexpected read'),
            open: (_) => fail('unexpected login'),
          ),
          throwsA(isA<PublishingException>()),
        );
      }
    },
  );
  test(
    'secret list redeems the browser code at the selected host for the signed-in publisher',
    () async {
      final host = Uri.parse('https://publisher.example.org');
      const did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa', game = '3k2a222222222';
      final flow = 'a' * 24, code = 'b' * 43;
      final browser = host.resolve('/auth/continue?flow=$flow');
      late String challenge;
      late Uri loopback;
      final client = MockClient((req) async {
        expect(req.url.origin, host.origin);
        if (req.url.path == '/auth/publisher-secret/start') {
          final params = req.url.queryParameters;
          expect(params['handle'], did);
          challenge = params['handoff']!;
          loopback = Uri(
            scheme: 'http',
            host: '127.0.0.1',
            port: int.parse(params['port']!),
            path: OAuthLoopback.path,
          );
          return http.Response(
            jsonEncode({'flow': flow, 'authorizationUrl': browser.toString()}),
            200,
          );
        }
        expect(req.url, host.resolve('/publisher/secret?flow=$flow'));
        expect(req.method, 'POST');
        expect(req.followRedirects, false);
        expect(
          hashSecret(req.headers['authorization']!.substring(7)),
          challenge,
        );
        expect(req.headers['x-devolve-publisher-code'], code);
        expect(jsonDecode(req.body), {
          'action': 'list',
          'game': game,
          'publisher': did,
        });
        return http.Response('{"secrets":[]}', 200);
      });
      final result = await manageWorkerSecret(
        client: client,
        host: host,
        publisher: did,
        game: game,
        action: 'list',
        name: null,
        read: (_, _, _) => fail('unexpected repository read'),
        open: (uri) async {
          expect(uri, browser);
          final reply = await http.get(
            loopback.replace(
              queryParameters: {
                'state': flow,
                'iss': host.origin,
                'code': code,
              },
            ),
          );
          expect(reply.statusCode, 200);
        },
      );
      expect(result, {'secrets': []});
    },
  );
}
