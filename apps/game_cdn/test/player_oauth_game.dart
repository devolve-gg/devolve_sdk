import 'dart:js_interop';

import 'package:devolve_core/devolve_core.dart';
import 'package:web/web.dart' as web;

void main() {
  final sdk = Devolve(
    game:
        'at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/3k2a222222223',
  );
  final guest = sdk.attachSession(
    GuestPlayerSession(
      did: 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb',
      handle: 'guest.example.com',
      session: 'gs_fixture',
      sessionExpiresAt: DateTime.now().add(const Duration(minutes: 5)),
    ),
  );
  final button = web.document.querySelector('button')! as web.HTMLButtonElement;
  final status = web.document.querySelector('output')!;
  button.addEventListener(
    'click',
    ((web.Event _) async {
      button.disabled = true;
      try {
        await guest.linkAccount(handle: 'alice.example.com');
        status.textContent = 'Linked';
      } catch (error) {
        status.textContent = error.toString();
      } finally {
        button.disabled = false;
      }
    }).toJS,
  );
}
