import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

part 'rig.dart';
part 'glb.dart';

typedef Json = Map<String, dynamic>;

final class AnimationProblem implements Exception {
  const AnimationProblem(
    this.path,
    this.expected, {
    this.code = 'invalid_document',
  });
  final String path, expected, code;
  Json toJson() => {'code': code, 'path': path, 'expected': expected};
  @override
  String toString() => '$code at $path: expected $expected';
}

final class AnimationLimits {
  const AnimationLimits({
    this.bytes = 65536,
    this.tracks = 32,
    this.keys = 256,
    this.events = 64,
    this.durationMs = 10000,
  });
  final int bytes, tracks, keys, events, durationMs;
  Json toJson() => {
    'bytes': bytes,
    'tracks': tracks,
    'keys': keys,
    'events': events,
    'durationMs': durationMs,
  };
}

final class AnimationBinding {
  AnimationBinding({
    required List<double> start,
    required List<double> end,
    this.unit = 1,
    List<double> facing = const [0, 0, -1],
    List<double> scale = const [1, 1, 1],
    this.pitch = 0,
    this.spin = 0,
  }) : start = List.unmodifiable(start),
       end = List.unmodifiable(end),
       scale = List.unmodifiable(scale) {
    if (!unit.isFinite ||
        unit <= 0 ||
        !pitch.isFinite ||
        !spin.isFinite ||
        [
          start,
          end,
          scale,
          facing,
        ].any((v) => v.length != 3 || v.any((x) => !x.isFinite))) {
      throw const AnimationProblem(
        'binding',
        'finite XYZ values and positive unit',
      );
    }
    var dx = end[0] - start[0], dz = end[2] - start[2];
    if (dx == 0 && dz == 0) {
      dx = facing[0];
      dz = facing[2];
    }
    final n = math.sqrt(dx * dx + dz * dz);
    if (n == 0 || !n.isFinite) {
      throw const AnimationProblem('facing', 'nonzero horizontal direction');
    }
    _rightX = -dz / n;
    _rightZ = dx / n;
  }
  final List<double> start, end, scale;
  final double unit, pitch, spin;
  late final double _rightX, _rightZ;
}

final class AnimationPose {
  const AnimationPose(
    this.position,
    this.scale,
    this.pitch,
    this.spin, {
    this.rotation,
    this.visible = true,
    this.opacity = 1,
    this.emissive = 1,
  });
  final List<double>? rotation;
  final bool visible;
  final double opacity, emissive;
  final List<double> position, scale;
  final double pitch, spin;
  Json toJson() => {
    'position': position,
    'scale': scale,
    'pitch': pitch,
    'spin': spin,
    if (rotation != null) ...{
      'rotation': rotation,
      'visible': visible,
      'opacity': opacity,
      'emissive': emissive,
    },
  };
}

final class _Key {
  _Key(this.time, this.values, this.ease);
  final double time;
  final List<double> values;
  final Object ease;
}

List<double> _at(List<_Key> keys, double t, {bool rotation = false}) {
  if (t <= keys.first.time) return keys.first.values;
  if (t >= keys.last.time) return keys.last.values;
  var a = 0, b = keys.length - 1;
  while (b - a > 1) {
    final mid = (a + b) ~/ 2;
    if (keys[mid].time <= t) {
      a = mid;
    } else {
      b = mid;
    }
  }
  final l = keys[a], r = keys[b];
  if (t == l.time || l.ease == 'step') return l.values;
  final x = (t - l.time) / (r.time - l.time);
  final f = switch (l.ease) {
    'smoothstep' => x * x * (3 - 2 * x),
    List<double> curve => _bezier(curve, x),
    _ => x,
  };
  if (rotation) return _slerp(l.values, r.values, f);
  return [
    for (var i = 0; i < l.values.length; i++)
      l.values[i] + f * (r.values[i] - l.values[i]),
  ];
}

final class _Target {
  _Target(this.binding, {this.node, this.articulated = false});
  final AnimationBinding binding;
  final AnimationNode? node;
  final bool articulated;
  final tracks = <String, List<_Key>>{};
  final native = <String, List<_Key>>{};
  double startMs = 0;
  AnimationPose sample(double t) {
    List<double>? read(String ch) {
      final keys = tracks[ch];
      return keys == null ? null : _at(keys, t, rotation: ch == 'rotation');
    }

    List<double>? imported(String ch) {
      final keys = native[ch];
      return keys == null || t < startMs
          ? null
          : _at(keys, t - startMs, rotation: ch == 'rotation');
    }

    double scalar(String ch, [double fallback = 0]) =>
        read(ch)?.first ?? fallback;
    final b = binding;
    final p = scalar('path.progress'), s = scalar('path.side');
    final offset = [s * b._rightX, scalar('path.lift'), s * b._rightZ];
    final local = read('position') ?? _zero, scale = read('scale') ?? _ones;
    final translation = imported('translation');
    final pitch = b.pitch + scalar('pitch'), spin = b.spin + scalar('spin');
    List<double>? rotation;
    if (articulated) {
      final authored = read('rotation');
      final rest = node?.rotation ?? _angles(b.pitch, b.spin);
      rotation =
          imported('rotation') ??
          (authored != null
              ? _product(rest, authored)
              : node == null
              ? _angles(pitch, spin)
              : _product(rest, _angles(pitch, spin)));
    }
    return AnimationPose(
      [
        for (var i = 0; i < 3; i++)
          translation != null
              ? b.unit * translation[i]
              : b.start[i] +
                    p * (b.end[i] - b.start[i]) +
                    b.unit * (offset[i] + local[i]),
      ],
      List<double>.of(
        imported('scale') ??
            [for (var i = 0; i < 3; i++) b.scale[i] * scale[i]],
      ),
      pitch,
      spin,
      rotation: rotation == null ? null : List<double>.of(rotation),
      visible: scalar('visible', 1) == 1,
      opacity: scalar('material.opacity', 1),
      emissive: scalar('material.emissive', 1),
    );
  }
}

final _id = RegExp(r'^[A-Za-z][A-Za-z0-9_.-]{0,63}$');

final class AnimationClip {
  AnimationClip._(
    this.durationMs,
    this._targets,
    this._events,
    this.warnings,
    this.rig,
  );
  final AnimationRig? rig;
  static const articulatedChannels = [
    ...channels,
    'rotation',
    'visible',
    'material.opacity',
    'material.emissive',
  ];
  static const channels = [
    'path.progress',
    'path.side',
    'path.lift',
    'position',
    'scale',
    'pitch',
    'spin',
  ];
  final int durationMs;
  final Map<String, _Target> _targets;
  final List<Json> _events;
  final List<String> warnings;

  static List<Json> validate(
    Json document,
    Map<String, AnimationBinding> bindings, {
    AnimationLimits limits = const AnimationLimits(),
    Set<String> effects = const {},
    AnimationRig? rig,
  }) {
    try {
      final clip = AnimationClip.compile(
        document,
        bindings,
        limits: limits,
        effects: effects,
        rig: rig,
      );
      return [
        for (final w in clip.warnings) {'warning': w},
      ];
    } on AnimationProblem catch (e) {
      return [e.toJson()];
    }
  }

  factory AnimationClip.parse(
    String source,
    Map<String, AnimationBinding> bindings, {
    AnimationLimits limits = const AnimationLimits(),
    Set<String> effects = const {},
    AnimationRig? rig,
  }) {
    if (source.length > limits.bytes ||
        utf8.encode(source).length > limits.bytes) {
      throw AnimationProblem('clip', 'at most ${limits.bytes} UTF-8 bytes');
    }
    try {
      final data = jsonDecode(source);
      if (data is Json) {
        return AnimationClip.compile(
          data,
          bindings,
          limits: limits,
          effects: effects,
          rig: rig,
        );
      }
    } on FormatException {
      throw const AnimationProblem('clip', 'valid JSON');
    }
    throw const AnimationProblem('clip', 'object');
  }

  factory AnimationClip.compile(
    Json document,
    Map<String, AnimationBinding> bindings, {
    AnimationLimits limits = const AnimationLimits(),
    Set<String> effects = const {},
    AnimationRig? rig,
  }) {
    Never fail(String path, String expected) =>
        throw AnimationProblem(path, expected);
    final ids = <String>{};
    String identifier(dynamic v, String path, {bool unique = false}) {
      if (v is! String || !_id.hasMatch(v)) {
        fail(path, 'symbolic ID (1–64 ASCII characters)');
      }
      if (unique && !ids.add(v)) fail(path, 'unique ID');
      return v;
    }

    Json object(dynamic v, String path, List<String> fields) {
      if (v is! Json || v.keys.any((k) => !fields.contains(k))) {
        fail(path, 'object with only $fields');
      }
      identifier(v['id'], '$path.id', unique: true);
      return v;
    }

    List array(dynamic v, String path, int max) {
      if (v is! List || v.length > max) {
        fail(path, 'array with at most $max items');
      }
      return v;
    }

    int integer(dynamic v, String path, int min, int max) {
      if (v is! num || !v.isFinite || v < min || v > max || v != v.toInt()) {
        fail(path, 'integer $min..$max');
      }
      return v.toInt();
    }

    double scalar(dynamic v, String path) {
      if (v is! num || !v.isFinite || v.abs() > 10000) {
        fail(path, 'finite number in [-10000,10000]');
      }
      return v.toDouble();
    }

    object(document, 'clip', [
      'format',
      'version',
      'id',
      'durationMs',
      'tracks',
      'events',
      if (rig != null) 'native',
    ]);
    if (document['format'] != 'devolve.animation') {
      fail('format', 'devolve.animation');
    }
    if (document['version'] != 2) fail('version', '2');
    final duration = integer(
      document['durationMs'],
      'durationMs',
      1,
      limits.durationMs,
    );
    final targets = bindings.map(
      (id, binding) => MapEntry(id, _Target(binding, articulated: rig != null)),
    );
    if (rig != null) {
      for (final n in rig.nodes.values) {
        if (targets.containsKey(n.id)) {
          fail(n.id, 'distinct root and child IDs');
        }
        final parent = targets[n.parent] ?? fail(n.parent, 'bound parent');
        final unit = parent.binding.unit;
        final rest = [for (final v in n.position) v * unit];
        targets[n.id] = _Target(
          AnimationBinding(start: rest, end: rest, unit: unit, scale: n.scale),
          node: n,
          articulated: true,
        );
      }
      if (document.containsKey('native')) {
        final native = _fields(document['native'], ['ref', 't'], 'native');
        final ref = identifier(native['ref'], 'native.ref');
        final start = integer(native['t'], 'native.t', 0, duration);
        final channels =
            rig._animations[ref] ?? fail('native.ref', 'declared animation');
        for (final c in channels) {
          targets[c.id]!
            ..startMs = start.toDouble()
            ..native[c.path] = c.keys;
        }
      }
    }
    final warnings = <String>[];
    final tracks = array(document['tracks'], 'tracks', limits.tracks);
    var count = 0;
    for (final (i, value) in tracks.indexed) {
      final path = 'tracks[$i]';
      final track = object(value, path, ['id', 'target', 'channel', 'keys']);
      final target = identifier(track['target'], '$path.target');
      final writers =
          targets[target]?.tracks ?? fail('$path.target', 'declared target');
      final ch = track['channel'];
      final allowed = rig == null ? channels : articulatedChannels;
      if (ch is! String || !allowed.contains(ch)) {
        fail('$path.channel', '$allowed');
      }
      final bound = targets[target]!;
      final node = bound.node;
      final rotation = ['rotation', 'pitch', 'spin'].contains(ch);
      final nativePath = rotation
          ? 'rotation'
          : ch == 'position'
          ? 'translation'
          : ch;
      if (node?.socket == true ||
          node != null && ch.startsWith('path.') ||
          ch.startsWith('material.') && node?.material == null) {
        fail('$path.channel', 'writable channel for this node');
      }
      if (bound.native.containsKey(nativePath) ||
          rotation &&
              (writers.containsKey('rotation') ||
                  ch == 'rotation' &&
                      (writers.containsKey('spin') ||
                          writers.containsKey('pitch')))) {
        fail('$path.channel', 'one author per local transform');
      }
      if (writers.containsKey(ch) ||
          ch == 'position' && writers.keys.any((k) => k.startsWith('path.')) ||
          ch.startsWith('path.') && writers.containsKey('position')) {
        fail(
          '$path.channel',
          'one writer per channel and either path or local position',
        );
      }
      final values = array(track['keys'], '$path.keys', limits.keys - count);
      if (values.isEmpty) fail('$path.keys', 'at least one key');
      count += values.length;
      final keys = writers[ch] = <_Key>[];
      for (final (j, raw) in values.indexed) {
        final at = '$path.keys[$j]';
        final key = object(raw, at, ['id', 't', 'value', 'ease']);
        final time = integer(
          key['t'],
          '$at.t',
          keys.isEmpty ? 0 : keys.last.time.toInt() + 1,
          duration,
        );
        final rawEase = key.containsKey('ease')
            ? key['ease']
            : ch == 'visible'
            ? 'step'
            : 'linear';
        final Object ease;
        if (rig != null && rawEase is List) {
          final curve = _vector(rawEase, 4, '$at.ease');
          if (curve.any((v) => v < 0 || v > 1) || curve[0] > curve[2]) {
            fail('$at.ease', 'bounded monotone x controls');
          }
          ease = curve;
        } else if (rawEase is String &&
            ['linear', 'step', 'smoothstep'].contains(rawEase)) {
          ease = rawEase;
        } else {
          fail('$at.ease', 'linear, step, smoothstep or supported curve');
        }
        final v = key['value'];
        if (ch == 'visible' && (v is! bool || ease != 'step')) {
          fail(at, 'step visibility with Boolean value');
        }
        final nums = switch (ch) {
          'scale' || 'position' => _vector(v, 3, '$at.value'),
          'rotation' => _quat(v, '$at.value'),
          'visible' => <double>[v == true ? 1 : 0],
          _ => [scalar(v, '$at.value')],
        };
        if (ch.startsWith('material.') &&
            (nums.first < 0 ||
                nums.first > (ch == 'material.opacity' ? 1 : 16))) {
          fail(at, 'opacity 0..1 or emissive 0..16');
        }
        if (ch == 'scale' && nums.any((x) => x <= 0)) {
          warnings.add('$at: non-positive scale');
        }
        keys.add(_Key(time.toDouble(), nums, ease));
      }
    }
    final events = <Json>[];
    for (final (i, raw) in array(
      document['events'],
      'events',
      limits.events,
    ).indexed) {
      final path = 'events[$i]';
      final marker = raw is Json && raw['kind'] == 'marker';
      final audio = rig != null && raw is Json && raw['kind'] == 'audio';
      final timed =
          rig != null &&
          raw is Json &&
          raw['kind'] == 'effect' &&
          raw.containsKey('durationMs');
      final e = object(raw, path, [
        'id',
        't',
        'kind',
        if (marker) 'name' else ...['optional', 'target', 'ref'],
        if (audio) 'gain',
        if (timed) ...['durationMs', 'seed', 'intensity', 'destination'],
      ]);
      final t = integer(e['t'], '$path.t', 0, duration);
      List<double>? point;
      if (marker) {
        identifier(e['name'], '$path.name');
      } else {
        if ((!audio && e['kind'] != 'effect') || e['optional'] != true) {
          fail(path, 'marker or optional effect');
        }
        final target = identifier(e['target'], '$path.target');
        final ref = identifier(e['ref'], '$path.ref');
        if (audio && e.containsKey('gain')) {
          final v = scalar(e['gain'], '$path.gain');
          if (v < 0 || v > 1) fail(path, 'gain in [0,1]');
        }
        var unavailable = false;
        if (timed) {
          integer(e['durationMs'], '$path.durationMs', 1, duration - t);
          if (e.containsKey('seed')) {
            integer(e['seed'], '$path.seed', 0, 2147483647);
          }
          if (e.containsKey('intensity')) {
            final v = scalar(e['intensity'], '$path.intensity');
            if (v < 0 || v > 4) fail(path, 'intensity in [0,4]');
          }
          if (e.containsKey('destination')) {
            final dest = e['destination'];
            if (dest is List) {
              point = List.unmodifiable(_vector(dest, 3, '$path.destination'));
            } else {
              unavailable = !targets.containsKey(
                identifier(dest, '$path.destination'),
              );
            }
          }
        }
        if (!(audio ? rig.sounds : effects).contains(ref) ||
            !targets.containsKey(target) ||
            unavailable) {
          warnings.add('$path: skipped unavailable $ref on $target');
          continue;
        }
      }
      final before = events.indexWhere((v) => v['t'] > t);
      events.insert(
        before < 0 ? events.length : before,
        Map.unmodifiable({...e, 't': t, 'destination': ?point}),
      );
    }
    if (utf8.encode(jsonEncode(document)).length > limits.bytes) {
      fail('clip', 'at most ${limits.bytes} UTF-8 bytes');
    }
    return AnimationClip._(
      duration,
      targets,
      events,
      List.unmodifiable(warnings),
      rig,
    );
  }

  double clamp(double t) {
    if (!t.isFinite) throw const AnimationProblem('timeMs', 'finite number');
    return t.clamp(0, durationMs).toDouble();
  }

  Map<String, AnimationPose> sample(double timeMs) {
    final t = clamp(timeMs);
    return {for (final e in _targets.entries) e.key: e.value.sample(t)};
  }

  Json sampleFrame(double timeMs) {
    final t = clamp(timeMs);
    final poses = sample(t);
    final frame = <String, dynamic>{
      'timeMs': t,
      'poses': {for (final e in poses.entries) e.key: e.value.toJson()},
      'events': <Json>[],
    };
    if (rig == null) return frame;
    final world = <String, List<double>>{};
    for (final e in poses.entries) {
      final local = _matrix(e.value);
      final parent = _targets[e.key]!.node?.parent;
      world[e.key] = parent == null ? local : _multiply(world[parent]!, local);
    }
    List<double> point(String id) => world[id]!.sublist(12, 15);
    frame['world'] = world;
    frame['activeEffects'] = [
      for (final e in _events)
        if (e.containsKey('durationMs') &&
            t >= e['t'] &&
            t < e['t'] + e['durationMs'])
          {
            ...e,
            'ageMs': t - e['t'],
            'seed': e['seed'] ?? 0,
            'intensity': e['intensity'] ?? 1,
            'origin': point(e['target']),
            if (e['destination'] is String)
              'destination': point(e['destination']),
          },
    ];
    return frame;
  }

  List<Json> eventsBetween(
    double from,
    double to, {
    bool includeAudio = false,
  }) {
    if (!from.isFinite || !to.isFinite) {
      throw const AnimationProblem('range', 'finite times');
    }
    return [
      for (final e in _events)
        if (e['t'] > from &&
            e['t'] <= to &&
            (includeAudio || e['kind'] != 'audio'))
          e,
    ];
  }

  AnimationPlayback start({bool audio = false}) =>
      AnimationPlayback._(this, audio);
}

final class AnimationPlayback {
  AnimationPlayback._(this.clip, this.audio);
  final bool audio;
  final AnimationClip clip;
  double _time = -1;
  bool _closed = false;
  double get timeMs => math.max(0, _time);

  /// First advance includes t=0. Call advance(0) to draw the initial frame.
  Json advance(double timeMs) => _frame(timeMs, false);
  Json seek(double timeMs) => _frame(timeMs, true);
  Json _frame(double timeMs, bool silent) {
    if (_closed) throw StateError('Playback disposed');
    final t = clip.clamp(timeMs);
    if (!silent && t < _time) {
      throw const AnimationProblem('timeMs', 'monotonic time or explicit seek');
    }
    final events = silent
        ? <Json>[]
        : clip.eventsBetween(_time, t, includeAudio: audio);
    _time = t;
    return clip.sampleFrame(t)..['events'] = events;
  }

  void dispose() {
    _closed = true;
  }
}
