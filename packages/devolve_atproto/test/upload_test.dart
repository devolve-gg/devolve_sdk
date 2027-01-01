import 'dart:convert';

import 'package:devolve_atproto/devolve_atproto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  final pds = Uri.https('pds.example.com');
  const bytes = [1, 2, 3];
  final cid = fileCid(bytes);
  final blob = {
    r'$type': 'blob',
    'size': 3,
    'mimeType': 'image/jpeg',
    'ref': {r'$link': cid},
  };
  http.Client returning(Object? reply) => MockClient((request) async {
    expect(request.followRedirects, isFalse);
    expect(request.bodyBytes, bytes);
    return http.Response(jsonEncode({'blob': reply}), 200);
  });

  test(
    'exact bytes and MIME for images, sniffing allowed for generic builds',
    () async {
      expect(await uploadBlob(returning(blob), pds, bytes), blob);
      expect(
        await uploadBlob(returning(blob), pds, bytes, mimeType: 'image/jpeg'),
        blob,
      );
      for (final change in [
        {'mimeType': 'image/png'},
        {'size': 3.0},
        {
          'ref': {
            r'$link': fileCid([3, 2, 1]),
          },
        },
        {'ref': null},
      ]) {
        await expectLater(
          uploadBlob(
            returning({...blob, ...change}),
            pds,
            bytes,
            mimeType: 'image/jpeg',
          ),
          throwsA(isA<BlobUploadException>()),
        );
      }
    },
  );

  test('insecure origins and oversized replies are rejected', () async {
    await expectLater(
      uploadBlob(returning(blob), Uri.http('pds.example.com'), bytes),
      throwsArgumentError,
    );
    await expectLater(
      uploadBlob(returning('x' * 65536), pds, bytes),
      throwsA(isA<BlobUploadException>()),
    );
  });
}
