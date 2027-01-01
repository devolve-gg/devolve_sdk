part of 'clip.dart';

const _identity = <double>[0, 0, 0, 1];
const _zero = <double>[0, 0, 0];
const _ones = <double>[1, 1, 1];

Never _invalid(String path, String message) =>
    throw AnimationProblem(path, message);
String _name(dynamic value, String path) =>
    value is String && _id.hasMatch(value)
    ? value
    : _invalid(path, 'symbolic ID');
List _items(dynamic value, int max, String path) =>
    value is List && value.length <= max
    ? value
    : _invalid(path, 'array of at most $max items');
Json _fields(dynamic value, List<String> allowed, String path) =>
    value is Json && value.keys.every(allowed.contains)
    ? value
    : _invalid(path, 'object with only $allowed');

List<double> _vector(dynamic value, int size, String path) {
  if (value is! List ||
      value.length != size ||
      value.any((n) => n is! num || !n.isFinite || n.abs() > 10000)) {
    _invalid(path, '$size finite components within ±10000');
  }
  return [for (final n in value) (n as num).toDouble()];
}

List<double> _unit(List<double> v) {
  final length = math.sqrt(v.fold<double>(0, (s, n) => s + n * n));
  return [for (final n in v) n / length];
}

List<double> _quat(dynamic value, String path) {
  final q = _vector(value, 4, path);
  if (q.any((v) => v.abs() > 1) ||
      (q.fold<double>(0, (s, n) => s + n * n) - 1).abs() > .0001) {
    _invalid(path, 'unit [x,y,z,w] quaternion');
  }
  return _unit(q);
}

List<double> _product(List<double> a, List<double> b) => [
  a[3] * b[0] + a[0] * b[3] + a[1] * b[2] - a[2] * b[1],
  a[3] * b[1] - a[0] * b[2] + a[1] * b[3] + a[2] * b[0],
  a[3] * b[2] + a[0] * b[1] - a[1] * b[0] + a[2] * b[3],
  a[3] * b[3] - a[0] * b[0] - a[1] * b[1] - a[2] * b[2],
];
List<double> _angles(double pitch, double spin) {
  final x = pitch * math.pi / 360, y = spin * math.pi / 360;
  return _product(
    [0, math.sin(y), 0, math.cos(y)],
    [math.sin(x), 0, 0, math.cos(x)],
  );
}

List<double> _slerp(List<double> a, List<double> b, double f) {
  var dot = 0.0;
  for (var i = 0; i < 4; i++) {
    dot += a[i] * b[i];
  }
  final sign = dot < 0 ? -1.0 : 1.0;
  final theta = math.acos(dot.abs().clamp(0.0, 1.0));
  final wa = theta < 1e-6 ? 1 - f : math.sin((1 - f) * theta);
  final wb = sign * (theta < 1e-6 ? f : math.sin(f * theta));
  return _unit([for (var i = 0; i < 4; i++) wa * a[i] + wb * b[i]]);
}

double _bezier(List<double> points, double x) {
  double cubic(double a, double b, double t) {
    final s = 1 - t;
    return 3 * t * s * (s * a + t * b) + t * t * t;
  }

  var lo = 0.0, hi = 1.0;
  for (var i = 0; i < 32; i++) {
    final mid = (lo + hi) / 2;
    if (cubic(points[0], points[2], mid) < x) {
      lo = mid;
    } else {
      hi = mid;
    }
  }
  return cubic(points[1], points[3], (lo + hi) / 2);
}

// Keep complete matrices. Decomposing after nonuniform parent scaling loses shear.
List<double> _matrix(AnimationPose p) {
  final [x, y, z, w] = p.rotation!;
  final [a, b, c] = p.scale;
  return [
    (1 - 2 * y * y - 2 * z * z) * a,
    2 * (x * y + z * w) * a,
    2 * (x * z - y * w) * a,
    0,
    2 * (x * y - z * w) * b,
    (1 - 2 * x * x - 2 * z * z) * b,
    2 * (y * z + x * w) * b,
    0,
    2 * (x * z + y * w) * c,
    2 * (y * z - x * w) * c,
    (1 - 2 * x * x - 2 * y * y) * c,
    0,
    ...p.position,
    1,
  ];
}

List<double> _multiply(List<double> a, List<double> b) => [
  for (var col = 0; col < 16; col += 4)
    for (var row = 0; row < 4; row++)
      a[row] * b[col] +
          a[4 + row] * b[col + 1] +
          a[8 + row] * b[col + 2] +
          a[12 + row] * b[col + 3],
];

final class AnimationNode {
  AnimationNode._(
    this.id,
    this.parent,
    this.position,
    this.rotation,
    this.scale,
    this.socket,
    this.joint,
    this.material,
  );
  final String id, parent;
  final List<double> position, rotation, scale;
  final bool socket, joint;
  final String? material;
  Json toJson() => {
    'id': id,
    'parent': parent,
    'position': position,
    'rotation': rotation,
    'scale': scale,
    if (socket) 'socket': true,
    if (joint) 'joint': true,
    if (material != null) 'material': material,
  };
}

final class _NativeTrack {
  _NativeTrack(this.id, this.path, this.keys);
  final String id, path;
  final List<_Key> keys;
  Json toJson() => {
    'target': id,
    'path': path,
    'times': [for (final k in keys) k.time],
    'values': [for (final k in keys) List<double>.of(k.values)],
    'interpolation': keys.first.ease == 'step' ? 'STEP' : 'LINEAR',
  };
}

/// Game-declared scene hierarchy. Root bindings are supplied separately.
final class AnimationRig {
  AnimationRig._(this.nodes, this.sounds, this._animations);
  final Map<String, AnimationNode> nodes;
  final Set<String> sounds;
  final Map<String, List<_NativeTrack>> _animations;
  Iterable<String> get animations => _animations.keys;
  Iterable<String> get sockets =>
      nodes.values.where((n) => n.socket).map((n) => n.id);
  Json toJson() => {
    'nodes': [for (final n in nodes.values) n.toJson()],
    'sounds': sounds.toList(),
    'animations': [
      for (final entry in _animations.entries)
        {
          'id': entry.key,
          'channels': [for (final c in entry.value) c.toJson()],
        },
    ],
  };

  factory AnimationRig.fromGlb(
    Uint8List bytes, {
    required String root,
    Set<String> sockets = const {},
    Set<String> sounds = const {},
    Set<String> materials = const {},
  }) {
    try {
      return AnimationRig.fromJson(
        _GlbRig(bytes).read(root, sockets, sounds, materials),
      );
    } on FormatException {
      throw const AnimationProblem('glb.json', 'UTF-8 JSON');
    }
  }

  factory AnimationRig.fromJson(Json manifest) {
    _fields(manifest, ['nodes', 'sounds', 'animations'], 'rig');
    final nodes = <String, AnimationNode>{};
    final depth = <String, int>{};
    final roots = <String>{};
    var joints = 0;
    for (final raw in _items(manifest['nodes'], 128, 'nodes')) {
      final n = _fields(raw, [
        'id',
        'parent',
        'position',
        'rotation',
        'scale',
        'socket',
        'joint',
        'material',
      ], 'node');
      final id = _name(n['id'], 'node.id'),
          parent = _name(n['parent'], 'node.parent');
      if (!nodes.containsKey(parent)) roots.add(parent);
      if (nodes.containsKey(id) || roots.contains(id)) {
        _invalid(id, 'unique child after its parent');
      }
      depth[id] = (depth[parent] ?? 0) + 1;
      if (depth[id]! > 24) _invalid(id, 'at most 24 hierarchy levels');
      for (final flag in ['socket', 'joint']) {
        if (n.containsKey(flag) && n[flag] is! bool) {
          _invalid('$id.$flag', 'boolean');
        }
      }
      if (n['joint'] == true && ++joints > 64) _invalid(id, 'up to 64 joints');
      final scale = _vector(n['scale'] ?? _ones, 3, '$id.scale');
      if (scale.any((x) => x.abs() > 100 || x == 0)) {
        _invalid(id, 'nonzero rest scale up to 100');
      }
      nodes[id] = AnimationNode._(
        id,
        parent,
        List.unmodifiable(_vector(n['position'] ?? _zero, 3, '$id.position')),
        List.unmodifiable(_quat(n['rotation'] ?? _identity, '$id.rotation')),
        List.unmodifiable(scale),
        n['socket'] == true,
        n['joint'] == true,
        n.containsKey('material') ? _name(n['material'], '$id.material') : null,
      );
    }
    final sounds = <String>{
      for (final v in _items(manifest['sounds'] ?? [], 64, 'sounds'))
        _name(v, 'sound'),
    };
    final animations = <String, List<_NativeTrack>>{};
    var total = 0;
    for (final raw in _items(manifest['animations'] ?? [], 16, 'animations')) {
      final anim = _fields(raw, ['id', 'channels'], 'animation');
      final id = _name(anim['id'], 'animation.id');
      if (animations.containsKey(id)) _invalid(id, 'unique animation ID');
      final tracks = animations[id] = <_NativeTrack>[];
      for (final item in _items(anim['channels'], 128, id)) {
        final c = _fields(item, [
          'target',
          'path',
          'times',
          'values',
          'interpolation',
        ], id);
        final node = _name(c['target'], '$id.target'),
            path = _name(c['path'], '$id.path');
        if (nodes[node]?.socket != false ||
            !['translation', 'rotation', 'scale'].contains(path) ||
            tracks.any((track) => track.id == node && track.path == path)) {
          _invalid(id, 'one writer per declared, movable child transform');
        }
        final times = _items(c['times'], 4096, id),
            values = _items(c['values'], 4096, id);
        total += times.length;
        if (times.isEmpty || times.length != values.length || total > 16384) {
          _invalid(id, 'matching sample counts, 16384 total');
        }
        final mode = c['interpolation'] ?? 'LINEAR';
        if (!['LINEAR', 'STEP'].contains(mode)) {
          _invalid(id, 'LINEAR or STEP interpolation');
        }
        final keys = <_Key>[];
        for (final (i, time) in times.indexed) {
          if (time is! num ||
              !time.isFinite ||
              time < 0 ||
              time > 60000 ||
              keys.isNotEmpty && time <= keys.last.time) {
            _invalid(id, 'ascending native milliseconds in [0,60000]');
          }
          keys.add(
            _Key(
              time.toDouble(),
              path == 'rotation'
                  ? _quat(values[i], id)
                  : _vector(values[i], 3, id),
              mode == 'STEP' ? 'step' : 'linear',
            ),
          );
        }
        tracks.add(_NativeTrack(node, path, keys));
      }
      if (tracks.isEmpty) _invalid(id, 'at least one channel');
    }
    return AnimationRig._(
      Map.unmodifiable(nodes),
      Set.unmodifiable(sounds),
      animations,
    );
  }
}
