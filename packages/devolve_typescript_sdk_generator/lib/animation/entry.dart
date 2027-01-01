import 'dart:js_interop';
import 'dart:convert';
import 'package:devolve_animation/design.dart';
import 'package:devolve_core/devolve_core.dart'
    show AgentToolContent, DesignTool;

@JS('__devolveModule')
external set _module(JSObject value);
void main() => _module = createJSInteropWrapper(_Animation());

Object? _json(Object? v) => switch (v) {
  Map m => <String, dynamic>{
    for (final e in m.entries) e.key as String: _json(e.value),
  },
  List l => l.map(_json).toList(),
  _ => v,
};
Json _map(JSObject value) => _json(value.dartify()) as Json;
Map<String, AnimationBinding> _bindings(JSObject raw) {
  List<double> vector(List v) =>
      v.cast<num>().map((n) => n.toDouble()).toList();
  AnimationBinding parse(Json b) => AnimationBinding(
    start: vector(b['start']),
    end: vector(b['end']),
    unit: b['unit'] ?? 1.0,
    facing: vector(b['facing'] ?? [0, 0, -1]),
    scale: vector(b['scale'] ?? [1, 1, 1]),
    pitch: b['pitch'] ?? 0.0,
    spin: b['spin'] ?? 0.0,
  );
  return _map(raw).map((key, value) => MapEntry(key, parse(value)));
}

@JSExport()
class _Animation {
  JSAny? readGlb(JSUint8Array bytes, JSObject options) {
    final o = _map(options);
    Set<String> list(String name) => Set<String>.from(o[name] ?? []);
    return AnimationRig.fromGlb(
      bytes.toDart,
      root: o['root'],
      sockets: list('sockets'),
      materials: list('materials'),
      sounds: list('sounds'),
    ).toJson().jsify();
  }

  JSPromise<JSObject> openSlot(_SlotOptions options) => _openSlot(options).toJS;

  Future<JSObject> _openSlot(_SlotOptions o) async {
    final options = _Options(o);
    final features = _map(o.features);
    final slot = await AnimationSlot.open(
      store: _Store(o),
      session: options.session,
      slot: options.slot,
      baseline: _map(options.baseline),
      bindings: _bindings(options.bindings),
      rig: options.rig == null
          ? null
          : AnimationRig.fromJson(_map(options.rig!)),
      effects: options.effects?.toDart.map((v) => v.toDart).toSet() ?? {},
      onChange: () => options.changed(),
      features: AnimationFeatures(
        editor: features['editor'] == true,
        read: features['read'] == true,
        write: features['write'] == true,
        effects: features['effects'] == true,
      ),
    );
    return createJSInteropWrapper(_Slot(slot, options));
  }

  JSObject draft(_Options options) => createJSInteropWrapper(_Draft(options));

  JSAny? validate(
    JSObject document,
    JSObject bindings,
    JSArray<JSString> effects,
    JSObject? rig,
  ) {
    try {
      return AnimationClip.validate(
        _map(document),
        _bindings(bindings),
        rig: rig == null ? null : AnimationRig.fromJson(_map(rig)),
        effects: effects.toDart.map((s) => s.toDart).toSet(),
      ).jsify();
    } on AnimationProblem catch (e) {
      return [e.toJson()].jsify();
    } catch (_) {
      return [
        {
          'code': 'invalid_document',
          'path': 'input',
          'expected': 'document and XYZ bindings',
        },
      ].jsify();
    }
  }

  JSObject compile(
    JSObject document,
    JSObject bindings,
    JSArray<JSString> effects,
    JSObject? rig,
  ) => createJSInteropWrapper(
    _Clip(
      AnimationClip.compile(
        _map(document),
        _bindings(bindings),
        rig: rig == null ? null : AnimationRig.fromJson(_map(rig)),
        effects: effects.toDart.map((s) => s.toDart).toSet(),
      ),
    ),
  );
}

@JSExport()
class _Clip {
  _Clip(this._clip);
  final AnimationClip _clip;
  int get durationMs => _clip.durationMs;
  JSAny? get warnings => _clip.warnings.jsify();
  JSAny? sample(double t) =>
      _clip.sample(t).map((k, v) => MapEntry(k, v.toJson())).jsify();
  JSAny? eventsBetween(double from, double to) =>
      _clip.eventsBetween(from, to).jsify();
  JSAny? sampleFrame(double t) => _clip.sampleFrame(t).jsify();
  JSObject start([bool audio = false]) =>
      createJSInteropWrapper(_Playback(_clip.start(audio: audio)));
}

@JSExport()
class _Playback {
  _Playback(this._cursor);
  final AnimationPlayback _cursor;
  JSAny? advance(double t) => _cursor.advance(t).jsify();
  JSAny? seek(double t) => _cursor.seek(t).jsify();
  void dispose() => _cursor.dispose();
}

extension type _Options(JSObject _) implements JSObject {
  external String get session;
  external String get slot;
  external JSObject get baseline;
  external JSObject? get document;
  external JSObject get bindings;
  external JSObject? get rig;
  external JSArray<JSString>? get effects;
  external bool active();
  external void preview(String action, double timeMs);
  external void changed();
  external JSFunction? get storyboard;
  external JSPromise<JSUint8Array> storyboardBytes(JSArray<JSNumber> times);
}

@JSExport()
class _Draft {
  _Draft(_Options o)
    : this.wrap(
        o,
        AnimationDraft(
          session: o.session,
          slot: o.slot,
          baseline: _map(o.baseline),
          document: o.document == null ? null : _map(o.document!),
          bindings: _bindings(o.bindings),
          rig: o.rig == null ? null : AnimationRig.fromJson(_map(o.rig!)),
          effects: o.effects?.toDart.map((v) => v.toDart).toSet() ?? {},
          onChange: () => o.changed(),
        ),
      );
  _Draft.wrap(_Options o, this._draft) {
    _tools = animationDesignTools(
      () => _draft,
      active: () => o.active(),
      preview: (a, t) => o.preview(a, t),
      storyboard: o.storyboard == null
          ? null
          : (times) async =>
                (await o
                        .storyboardBytes(times.map((v) => v.toJS).toList().toJS)
                        .toDart)
                    .toDart,
    );
  }
  final AnimationDraft _draft;
  late final List<DesignTool> _tools;
  JSAny? get document => _draft.document.jsify();
  JSObject get clip => createJSInteropWrapper(_Clip(_draft.clip));
  int get revision => _draft.revision;
  bool get dirty => _draft.dirty;
  void markSaved() => _draft.markSaved();
  void close() => _draft.close();
  JSAny? edit(JSArray<JSObject> ops) =>
      _draft.edit(ops.toDart.map(_map).toList()).jsify();
  JSAny? undo() => _draft.undo().jsify();
  JSAny? redo() => _draft.redo().jsify();
  JSAny? get definitions => {
    for (final t in _tools)
      t.name: {'description': t.description, 'inputSchema': t.inputSchema},
  }.jsify();
  JSPromise<JSAny?> invoke(String name, JSObject args) =>
      _invoke(name, args).toJS;
  Future<JSAny?> _invoke(String name, JSObject args) async {
    final result = await _tools
        .singleWhere((t) => t.name == name)
        .handler(_map(args));
    if (result is List<AgentToolContent>) {
      final image = result.last.toJson();
      return {
        'kind': 'devolve.design.png',
        'metadata': jsonDecode(result.first.toJson()['text'] as String),
        'bytes': base64Decode(image['data'] as String),
      }.jsify();
    }
    return result.jsify();
  }
}

extension type _SlotOptions(JSObject _) implements JSObject {
  external JSObject get features;
  external JSPromise<JSObject?> loadRecord(String key);
  external JSPromise<JSString> saveRecord(
    String key,
    String source,
    String? revision,
  );
}

class _Store implements AnimationStore {
  _Store(this.o);
  final _SlotOptions o;
  @override
  Future<StoredAnimation?> load(String key) async {
    final raw = await o.loadRecord(key).toDart;
    if (raw == null) return null;
    final row = _map(raw);
    if (row['revision'] is! String || row['source'] is! String) {
      throw const FormatException('Invalid stored animation');
    }
    return (
      revision: row['revision'] as String,
      source: row['source'] as String,
    );
  }

  @override
  Future<String> save(
    String key,
    String source,
    String? expectedRevision,
  ) async {
    try {
      return (await o.saveRecord(key, source, expectedRevision).toDart).toDart;
    } catch (_) {
      // Dart 3.12 cannot box a rejected JS value when converting the
      // resulting Future back into a Promise. Always settle the caller's save.
      throw StateError('Animation storage rejected the save.');
    }
  }
}

@JSExport()
class _Slot {
  _Slot(this._slot, _Options options)
    : editor = _slot.draft == null
          ? null
          : createJSInteropWrapper(_Draft.wrap(options, _slot.draft!));
  final AnimationSlot _slot;
  final JSObject? editor;
  String get source => _slot.source.name;
  bool get canSave => _slot.canSave;
  JSObject get clip => createJSInteropWrapper(_Clip(_slot.clip));
  JSPromise<JSString> save(int expectedRevision, bool confirmed) => _slot
      .save(expectedRevision: expectedRevision, confirmed: confirmed)
      .then((s) => s.toJS)
      .toJS;
  void close() => _slot.close();
}
