export type XYZ = readonly [number, number, number];
export type Quaternion = readonly [number, number, number, number];
export type Key<T> = {
  id: string;
  t: number;
  value: T;
  ease?: 'linear' | 'step' | 'smoothstep' | readonly [number, number, number, number];
};
export type Track = { id: string; target: string } & (
  | { channel: 'position' | 'scale'; keys: Key<XYZ>[] }
  | { channel: 'rotation'; keys: Key<Quaternion>[] }
  | { channel: 'visible'; keys: Key<boolean>[] }
  | {
      channel:
        | 'path.progress'
        | 'path.side'
        | 'path.lift'
        | 'spin'
        | 'pitch'
        | 'material.opacity'
        | 'material.emissive';
      keys: Key<number>[];
    }
);
export type Effect = {
  kind: 'effect';
  target: string;
  ref: string;
  optional: true;
  durationMs?: number;
  seed?: number;
  destination?: string | XYZ;
  intensity?: number;
};
export type Cue = { id: string; t: number } & (
  | { kind: 'marker'; name: string }
  | Effect
  | { kind: 'audio'; target: string; ref: string; optional: true; gain?: number }
);
export interface AnimationDocument {
  format: 'devolve.animation';
  version: 2;
  id: string;
  durationMs: number;
  tracks: Track[];
  events: Cue[];
  native?: { ref: string; t: number };
}
export interface AnimationRig {
  nodes: {
    id: string;
    parent: string;
    position?: XYZ;
    rotation?: Quaternion;
    scale?: XYZ;
    joint?: boolean;
    socket?: boolean;
    material?: string;
  }[];
  sounds?: string[];
  animations?: {
    id: string;
    channels: {
      target: string;
      path: 'translation' | 'rotation' | 'scale';
      times: number[];
      values: (XYZ | Quaternion)[];
      interpolation?: 'LINEAR' | 'STEP';
    }[];
  }[];
}
export function readGlb(
  bytes: Uint8Array,
  options: { root: string; sockets?: string[]; materials?: string[]; sounds?: string[] },
): AnimationRig;
export type Bindings = Record<
  string,
  { start: XYZ; end: XYZ; unit?: number; facing?: XYZ; scale?: XYZ; pitch?: number; spin?: number }
>;
export type Poses = Record<
  string,
  {
    position: XYZ;
    scale: XYZ;
    pitch: number;
    spin: number;
    rotation?: Quaternion;
    visible?: boolean;
    opacity?: number;
    emissive?: number;
  }
>;
export type Frame = {
  timeMs: number;
  poses: Poses;
  events: Cue[];
  world?: Record<string, number[]>;
  activeEffects?: (Effect & {
    id: string;
    t: number;
    origin: XYZ;
    destination?: XYZ;
    ageMs: number;
    durationMs: number;
    seed: number;
    intensity: number;
  })[];
};
export interface Playback {
  advance(timeMs: number): Frame;
  seek(timeMs: number): Frame;
  dispose(): void;
}
export interface CompiledClip {
  readonly durationMs: number;
  readonly warnings: string[];
  sample(timeMs: number): Poses;
  sampleFrame(timeMs: number): Frame;
  eventsBetween(from: number, to: number): Cue[];
  start(audio?: boolean): Playback;
}
export function compile(
  document: AnimationDocument,
  bindings: Bindings,
  effects?: string[],
  rig?: AnimationRig,
): CompiledClip;
export function validate(
  document: unknown,
  bindings: Bindings,
  effects?: string[],
  rig?: AnimationRig,
): ({ code: string; path: string; expected: string } | { warning: string })[];

export type Edit = { op: string; [key: string]: unknown };
export type EditResult = { revision: number; code?: string; changed?: string[]; group?: number };
export type DesignPng = {
  kind: 'devolve.design.png';
  bytes: Uint8Array;
  metadata: Record<string, unknown>;
};
export interface Draft {
  readonly document: AnimationDocument;
  readonly clip: CompiledClip;
  readonly revision: number;
  readonly dirty: boolean;
  readonly tools: Record<
    string,
    {
      description: string;
      inputSchema: Record<string, unknown>;
      handler(args: Record<string, unknown>): Promise<Record<string, unknown> | DesignPng>;
    }
  >;
  edit(operations: Edit[]): EditResult;
  undo(): EditResult;
  redo(): EditResult;
  markSaved(): void;
  close(): void;
}
export interface DraftOptions {
  session: string;
  slot: string;
  baseline: AnimationDocument;
  document?: AnimationDocument;
  bindings: Bindings;
  effects?: string[];
  rig?: AnimationRig;
  active(): boolean;
  changed(): void;
  preview(action: 'play' | 'pause' | 'stop' | 'seek', timeMs: number): void;
  storyboard?(times: number[]): Promise<Uint8Array>;
}
export function createDraft(options: DraftOptions): Draft;

export interface AnimationStore {
  load(key: string): Promise<{ revision: string; source: string } | null>;
  save(key: string, source: string, expectedRevision: string | null): Promise<string>;
}
export interface AnimationFeatures {
  editor?: boolean;
  read?: boolean;
  write?: boolean;
  effects?: boolean;
}
export interface AnimationSlot {
  readonly source: 'disabled' | 'empty' | 'saved' | 'incompatible' | 'unavailable';
  readonly draft: Draft | null;
  readonly clip: CompiledClip;
  readonly canSave: boolean;
  save(options: { expectedRevision: number; confirmed: boolean }): Promise<string>;
  close(): void;
}
export function openSlot(
  options: Omit<DraftOptions, 'document'> & {
    features?: AnimationFeatures;
    store: AnimationStore;
  },
): Promise<AnimationSlot>;
export function publicAnimationStore(
  records: Pick<import('./index.js').PublicRecords, 'load' | 'save'>,
): AnimationStore;
