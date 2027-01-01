// Exercise the optional module as a strict TypeScript consumer.
import {
  compile,
  createDraft,
  readGlb,
  validate,
  type AnimationDocument,
  type Bindings,
} from 'devolve-sdk/animation';

export function rehearse(bytes: Uint8Array, bindings: Bindings, action: AnimationDocument) {
  const rig = readGlb(bytes, {
    root: 'actor',
    sockets: ['outlet'],
    sounds: ['click'],
    materials: ['alloy'],
  });
  const effects = ['pulse'];
  if (validate(action, bindings, effects, rig).some((d) => 'code' in d)) return null;
  const clip = compile(action, bindings, effects, rig);
  const cursor = clip.start(false);
  const frame = cursor.seek(500);
  const particle = frame.activeEffects?.[0];
  const origin: readonly number[] | undefined = particle?.origin;
  const matrix: number[] | undefined = frame.world?.outlet;
  const draft = createDraft({
    session: 'example',
    slot: 'demo',
    baseline: action,
    bindings,
    effects,
    rig,
    active: () => false,
    preview: (_, t) => cursor.seek(t),
    changed() {},
  });
  draft.close();
  cursor.dispose();
  return { origin, matrix, rotation: frame.poses.hinge.rotation };
}

import { openSlot, publicAnimationStore, type DraftOptions } from 'devolve-sdk/animation';
import type { PublicRecords } from 'devolve-sdk';

export async function readSaved(records: PublicRecords, options: DraftOptions) {
  const slot = await openSlot({
    ...options,
    features: { read: true, editor: true },
    store: publicAnimationStore(records),
  });
  const frame = slot.clip.sampleFrame(300);
  slot.close();
  return frame;
}
