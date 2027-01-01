const api = runtime.__devolveModule;
export const readGlb = (bytes, options) => api.readGlb(bytes, options);
export const compile = (document, bindings, effects = [], rig = null) =>
  api.compile(document, bindings, effects, rig);
export const validate = (document, bindings, effects = [], rig = null) =>
  api.validate(document, bindings, effects, rig);

export function createDraft(options) {
  const draft = api.draft({
    ...options,
    storyboardBytes: async (times) => options.storyboard(times),
  });
  return withTools(draft);
}

function withTools(draft) {
  const tools = draft.definitions;
  for (const [name, def] of Object.entries(tools)) {
    def.handler = (args) => draft.invoke(name, args);
  }
  return Object.assign(draft, { tools });
}

export async function openSlot(options) {
  const { store } = options;
  const slot = await api.openSlot({
    ...options,
    features: options.features ?? {},
    storyboardBytes: async (times) => options.storyboard(times),
    loadRecord: async (key) => {
      const row = await store.load(key);
      if (row === undefined) throw new Error('Storage must return null for an empty slot');
      return row;
    },
    saveRecord: async (key, source, revision) => store.save(key, source, revision),
  });
  const draft = slot.editor ? withTools(slot.editor) : null;
  return {
    draft,
    get source() {
      return slot.source;
    },
    get clip() {
      return slot.clip;
    },
    get canSave() {
      return slot.canSave;
    },
    async save({ expectedRevision, confirmed }) {
      if (!Number.isSafeInteger(expectedRevision) || confirmed !== true)
        throw new Error('Confirm the draft revision before saving');
      return slot.save(expectedRevision, confirmed);
    },
    close: () => slot.close(),
  };
}

export function publicAnimationStore(records) {
  return {
    async load(key) {
      const row = await records.load(key);
      if (row === null) return null;
      const { value, cid } = row;
      if (
        typeof value.$type !== 'string' ||
        Object.keys(value).length !== 2 ||
        typeof value.animation !== 'string'
      )
        throw new Error('Unexpected animation record');
      return { revision: cid, source: value.animation };
    },
    save(key, source, revision) {
      return records.save(
        key,
        { animation: source },
        revision === null ? { createOnly: true } : { expectedCid: revision },
      );
    },
  };
}
