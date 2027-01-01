import 'package:devolve_node/devolve_node.dart';
import 'package:test/test.dart';

void main() {
  group('GuestSessionSigner', () {
    final signer = GuestSessionSigner('node-secret-1'.codeUnits);
    final now = DateTime.utc(2026, 12, 1, 12);

    test('mints and verifies gs_ guest session tokens', () {
      final token = signer.mintGuestSession(
        'did:plc:alice0000000000000000000',
        handle: 'anon-abc123.pds.devolve.gg',
        now: now,
      );
      expect(token.startsWith('gs_'), isTrue);
      final check = signer.verifyGuestSession(
        token,
        now: now.add(const Duration(minutes: 5)),
      );
      expect(check.ok, isTrue);
      expect(check.session!.did, 'did:plc:alice0000000000000000000');
      expect(check.session!.handle, 'anon-abc123.pds.devolve.gg');
      expect(check.session!.guest, isTrue);
    });

    test('rejects tokens from a different secret or expired tokens', () {
      final other = GuestSessionSigner('node-secret-2'.codeUnits);
      final token = other.mintGuestSession(
        'did:plc:alice0000000000000000000',
        now: now,
        ttl: const Duration(minutes: 10),
      );
      expect(
        signer.verifyGuestSession(token, now: now).problem,
        TokenProblem.badSignature,
      );
      expect(
        other
            .verifyGuestSession(
              token,
              now: now.add(const Duration(minutes: 11)),
            )
            .problem,
        TokenProblem.expired,
      );
    });
  });
}
