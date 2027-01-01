part of 'draft.dart';

/// Host-selected capabilities for one session. Close and reopen on changes.
final class AnimationFeatures {
  const AnimationFeatures({
    this.editor = false,
    this.read = false,
    this.write = false,
    this.effects = false,
  });
  final bool editor, read, write, effects;
}

typedef StoredAnimation = ({String revision, String source});

/// Use a dedicated key per action. A null revision requires an atomic create.
/// Implementations must reject a stale revision and return the new revision.
abstract interface class AnimationStore {
  Future<StoredAnimation?> load(String key);
  Future<String> save(String key, String source, String? expectedRevision);
}

enum AnimationSource { disabled, empty, saved, incompatible, unavailable }

/// One editable action or a playback-only clip. A failed read never grants
/// permission to create or replace a record. No storage action is an MCP tool.
final class AnimationSlot {
  AnimationSlot._(
    this._store,
    this._key,
    this.source,
    this._revision,
    this._writable,
    this._clip,
    this.draft,
  );

  final AnimationStore _store;
  final String _key;
  final AnimationSource source;
  final AnimationClip _clip;
  final AnimationDraft? draft;
  String? _revision;
  final bool _writable;
  bool _saving = false, _closed = false;

  AnimationClip get clip => draft?.clip ?? _clip;
  bool get canSave =>
      _writable && !_closed && !_saving && draft?.closed == false;

  /// [baseline] must be a valid game-provided fallback for the current bindings.
  static Future<AnimationSlot> open({
    required AnimationStore store,
    required String session,
    required String slot,
    required Json baseline,
    required Map<String, AnimationBinding> bindings,
    AnimationFeatures features = const AnimationFeatures(),
    Set<String> effects = const {},
    AnimationRig? rig,
    AnimationLimits limits = const AnimationLimits(),
    void Function()? onChange,
  }) async {
    final available = features.effects ? Set<String>.of(effects) : <String>{};
    final targets = Map<String, AnimationBinding>.of(bindings);
    final fallback = AnimationClip.compile(
      baseline,
      targets,
      limits: limits,
      effects: available,
      rig: rig,
    );
    final original = jsonEncode(baseline);
    var clip = fallback;
    var source = AnimationSource.disabled;
    StoredAnimation? saved;
    if (features.read) {
      try {
        saved = await store.load(slot);
        if (saved == null) {
          source = AnimationSource.empty;
        } else {
          if (saved.revision.isEmpty) throw const FormatException();
          clip = AnimationClip.parse(
            saved.source,
            targets,
            limits: limits,
            effects: available,
            rig: rig,
          );
          source = AnimationSource.saved;
        }
      } on AnimationProblem {
        source = AnimationSource.incompatible;
      } on FormatException {
        source = AnimationSource.incompatible;
      } catch (_) {
        source = AnimationSource.unavailable;
      }
    }
    final draft = features.editor
        ? AnimationDraft(
            session: session,
            slot: slot,
            baseline: jsonDecode(original),
            document: source == AnimationSource.saved
                ? jsonDecode(saved!.source)
                : null,
            bindings: targets,
            effects: available,
            limits: limits,
            rig: rig,
            onChange: onChange,
          )
        : null;
    return AnimationSlot._(
      store,
      slot,
      source,
      saved?.revision,
      features.write &&
          (source == AnimationSource.empty || source == AnimationSource.saved),
      clip,
      draft,
    );
  }

  /// The host must confirm the exact revision with the player. A concurrent
  /// edit stays dirty even when the earlier snapshot is acknowledged.
  Future<String> save({
    required int expectedRevision,
    required bool confirmed,
  }) async {
    final current = draft;
    if (!confirmed ||
        !canSave ||
        current == null ||
        current.revision != expectedRevision) {
      throw StateError('Save requires a confirmed, current, writable draft.');
    }
    _saving = true;
    final snapshot = current._current;
    try {
      final next = await _store.save(_key, snapshot, _revision);
      if (next.isEmpty) throw const FormatException('Missing storage revision');
      _revision = next;
      if (!_closed && !current.closed) current._saved = snapshot;
      return next;
    } finally {
      _saving = false;
    }
  }

  void close() {
    _closed = true;
    draft?.close();
  }
}
