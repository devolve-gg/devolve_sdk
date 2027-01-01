import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:devolve_realtime/devolve_realtime.dart';
import 'package:devolve_worlds/pds.dart';
import 'package:test/test.dart';

void main() {
  const did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
  const service = {
    'id': '#atproto_pds',
    'type': 'AtprotoPersonalDataServer',
    'serviceEndpoint': 'https://pds.example.com/',
  };
  Uri? origin(List<Object> entries) =>
      pdsOriginFromDocument(did, {'id': did, 'service': entries});

  test(
    'web DID discovery requires a domain and scopes local ports to development',
    () {
      Uri? web(String did) =>
          webDidDocumentUri(did, allowPrivateNetwork: false);
      expect(
        web('did:web:studio.example.com'),
        Uri.https('studio.example.com', '/.well-known/did.json'),
      );
      expect(web('did:web:localhost%3A8100'), isNull);
      expect(web('did:web:studio.example.com:other'), isNull);
      expect(web('did:web:bad%'), isNull);
      expect(
        webDidDocumentUri(
          'did:web:localhost%3A8100',
          allowPrivateNetwork: true,
        ),
        Uri.parse('http://localhost:8100/.well-known/did.json'),
      );
    },
  );

  test('PDS discovery requires both service identifiers and a bare origin', () {
    expect(origin([service]), Uri.https('pds.example.com'));
    expect(
      origin([
        {...service, 'id': '$did#atproto_pds'},
      ]),
      origin([service]),
    );
    expect(
      origin([
        {...service, 'type': 'Other'},
      ]),
      isNull,
    );
    expect(
      origin([
        {...service, 'id': 'did:web:other.example#atproto_pds'},
      ]),
      isNull,
    );
    for (final value in [
      'http://pds.example.com',
      'https://pds.example.com/a',
      'https://pds.example.com?x=1',
      'https://pds.example.com/#x',
      'https://user@pds.example.com',
      'https://pds.example.com:8080',
    ]) {
      expect(
        origin([
          {...service, 'serviceEndpoint': value},
          service,
        ]),
        isNull,
        reason: value,
      );
    }
  });

  group('bounded public requests', () {
    late HttpServer server;
    late HttpClient client;
    late Uri base;
    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await server.close(force: true);
      });
      base = Uri.parse('http://127.0.0.1:${server.port}');
    });

    test('DID resolution selects the first matching service', () async {
      server.listen((request) {
        request.response.write(
          jsonEncode({
            'id': did,
            'service': [
              {
                ...service,
                'type': 'Other',
                'serviceEndpoint': 'https://other.example.com',
              },
              {...service, 'serviceEndpoint': base.origin},
            ],
          }),
        );
        request.response.close();
      });
      expect(
        await resolvePdsOrigin(
          client,
          did,
          plcDirectoryUrl: base.origin,
          allowPrivateNetwork: true,
        ),
        base.origin,
      );
    });

    test(
      'rejects redirects, oversized responses and open error bodies',
      () async {
        server.listen((request) async {
          final response = request.response;
          if (request.uri.path == '/error') {
            response.statusCode = 503;
            response.write('unavailable');
            await response.flush();
            return; // The reader must not wait for EOF.
          }
          if (request.uri.path == '/redirect') {
            response.statusCode = 302;
            response.headers.set(HttpHeaders.locationHeader, '/success');
          } else {
            response.write('12345');
          }
          await response.close();
        });
        for (final path in ['/error', '/redirect', '/success']) {
          final result = await boundedPublicGet(
            client,
            base.resolve(path),
            allowPrivateNetwork: true,
            maxBytes: 4,
            timeout: const Duration(seconds: 1),
          );
          expect(result.bytes, isNull);
          if (path == '/redirect') expect(result.status, 302);
        }
      },
    );

    test(
      'a continuous stream of small reads cannot extend the deadline',
      () async {
        server.listen((request) async {
          final response = request.response..bufferOutput = false;
          try {
            for (var i = 0; i < 60; i++) {
              response.write('a');
              await response.flush();
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
            await response.close();
          } on IOException {
            // Cancelled by the reader.
          }
        });
        await expectLater(
          boundedPublicGet(
            client,
            base,
            allowPrivateNetwork: true,
            maxBytes: 100,
            timeout: const Duration(milliseconds: 200),
          ),
          throwsA(isA<TimeoutException>()),
        );
      },
    );
  });
}
