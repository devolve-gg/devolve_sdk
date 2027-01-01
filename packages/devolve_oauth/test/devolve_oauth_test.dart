import 'dart:io';

import 'package:atproto_identity/atproto_identity.dart' show IdentityException;
import 'package:devolve_oauth/devolve_oauth.dart';
import 'package:test/test.dart';

void main() {
  test('OAuthLoopback rejects stray requests and consumes once', () async {
    final loopback = await OAuthLoopback.open(
      applicationName: 'Test App',
      accept: (uri) async => uri.queryParameters['state'] == 'good',
    );
    addTearDown(loopback.close);

    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    // Wrong path -> 404
    final badPath = await (await client.getUrl(
      loopback.redirectUri.replace(path: '/other'),
    )).close();
    expect(badPath.statusCode, 404);
    await badPath.drain<void>();

    // Rejected state -> 400
    final badState = await (await client.getUrl(
      loopback.redirectUri.replace(
        queryParameters: {'code': 'c1', 'state': 'bad', 'iss': 'https://as'},
      ),
    )).close();
    expect(badState.statusCode, 400);
    await badState.drain<void>();

    // Valid callback -> 200 and resolves future
    final ok = await (await client.getUrl(
      loopback.redirectUri.replace(
        queryParameters: {'code': 'c2', 'state': 'good', 'iss': 'https://as'},
      ),
    )).close();
    expect(ok.statusCode, 200);
    await ok.drain<void>();

    final received = await loopback.callback;
    expect(received.queryParameters['code'], 'c2');
  });

  test('pinned transport rejects internal and transition DNS answers', () {
    for (final address in [
      '0.0.0.0',
      '127.0.0.1',
      '10.2.3.4',
      '172.16.2.3',
      '192.168.1.1',
      '169.254.169.254',
      '100.100.100.200',
      '::1',
      'fc00::1',
      'fe80::1',
      '::ffff:169.254.169.254',
      '64:ff9b::a9fe:a9fe',
      '2002:7f00:1::',
    ]) {
      expect(
        DidWebClient.isPrivateAddress(InternetAddress(address)),
        isTrue,
        reason: address,
      );
    }
    for (final address in ['1.1.1.1', '2606:4700:4700::1111']) {
      expect(
        DidWebClient.isPrivateAddress(InternetAddress(address)),
        isFalse,
        reason: address,
      );
    }
  });

  test('DidWebClient.checkPublicUri rejects private/non-443/http URIs', () {
    expect(
      () => DidWebClient.checkPublicUri(Uri.parse('http://example.com')),
      throwsA(isA<IdentityException>()),
    );
    expect(
      () => DidWebClient.checkPublicUri(Uri.parse('https://127.0.0.1')),
      throwsA(isA<IdentityException>()),
    );
    expect(
      () => DidWebClient.checkPublicUri(Uri.parse('https://example.com:8443')),
      throwsA(isA<IdentityException>()),
    );
    expect(
      () => DidWebClient.checkPublicUri(Uri.parse('https://pds.devolve.gg')),
      returnsNormally,
    );
  });
}
