import 'package:devolve_animation/design.dart';
import 'package:devolve_animation/records.dart' show PublicAnimationStore;
import 'package:devolve_core/devolve_core.dart';

void main() {
  final store = PublicAnimationStore(
    PlayerSession.withAccessToken(
      did: 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa',
      pdsUrl: Uri.parse('https://pds.example'),
      accessToken: 'compile-only',
    ).publicRecords('com.example.workshop.animation'),
  );
  final animations = animationDesignTools(
    () => null,
    active: () => false,
    preview: (_, _) {},
  );
  if (animations.isEmpty || store.records.collection.isEmpty) {
    throw StateError('Missing workshop bindings');
  }
}
