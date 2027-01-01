part of 'clip.dart';

/// Strict single-buffer glTF 2.0 subset. Only validated transforms and
/// animation keys survive this pass. Rendering remains the host's job.
final class _GlbRig {
  _GlbRig(this.bytes);
  final Uint8List bytes;
  late ByteData data;
  late final List views, accessors;
  final used = <int>{};
  int decoded = 0;

  int _int(dynamic x, int min, int max, String path) =>
      x is int && x >= min && x <= max
      ? x
      : _invalid(path, 'integer $min..$max');
  int _index(dynamic x, List list, String path) =>
      _int(x, 0, list.length - 1, path);
  int _word(int offset) => data.getUint32(offset, Endian.little);

  Json read(
    String root,
    Set<String> sockets,
    Set<String> sounds,
    Set<String> materials,
  ) {
    if (bytes.length < 32 || bytes.length > 4194304) {
      _invalid('glb', '32 bytes to 4 MiB');
    }
    data = ByteData.sublistView(bytes);
    if (_word(0) != 0x46546c67 ||
        _word(4) != 2 ||
        _word(8) != bytes.length ||
        _word(16) != 0x4e4f534a) {
      _invalid('glb', 'GLB 2 header and JSON chunk');
    }
    final size = _word(12);
    final next = 20 + size;
    if (size % 4 != 0 ||
        size > 262144 ||
        next + 8 > bytes.length ||
        _word(next + 4) != 0x004e4942 ||
        _word(next) % 4 != 0 ||
        next + 8 + _word(next) != bytes.length) {
      _invalid('glb.chunks', 'one bounded JSON chunk and one BIN chunk');
    }
    final raw = jsonDecode(utf8.decode(Uint8List.sublistView(bytes, 20, next)));
    final doc = _fields(raw, [
      'asset',
      'scene',
      'scenes',
      'nodes',
      'skins',
      'animations',
      'meshes',
      'materials',
      'accessors',
      'bufferViews',
      'buffers',
    ], 'glb');
    final asset = _fields(doc['asset'], [
      'generator',
      'version',
      'copyright',
      'minVersion',
    ], 'asset');
    if (asset['version'] != '2.0' || (asset['minVersion'] ?? '2.0') != '2.0') {
      _invalid('glb.asset', 'glTF 2.0');
    }
    final buffers = _items(doc['buffers'], 1, 'buffers');
    if (buffers.isEmpty) _invalid('glb.buffers', 'one embedded buffer');
    final buffer = _fields(buffers.single, ['byteLength', 'name'], 'buffer');
    final length = _int(
      buffer['byteLength'],
      1,
      _word(next),
      'buffer.byteLength',
    );
    if (_word(next) - length > 3) _invalid('buffer', 'at most 3 padding bytes');
    data = ByteData.sublistView(bytes, next + 8, next + 8 + length);
    views = _items(doc['bufferViews'], 512, 'bufferViews');
    accessors = _items(doc['accessors'], 512, 'accessors');
    for (final raw in views) {
      final v = _fields(raw, [
        'buffer',
        'byteOffset',
        'byteLength',
        'byteStride',
        'target',
        'name',
      ], 'bufferView');
      _int(v['buffer'], 0, 0, 'bufferView.buffer');
      final offset = _int(v['byteOffset'] ?? 0, 0, length, 'bufferView.offset');
      _int(v['byteLength'], 1, length - offset, 'bufferView.length');
      if (v.containsKey('byteStride') &&
          _int(v['byteStride'], 4, 252, 'stride') % 4 != 0) {
        _invalid('stride', 'multiple of four');
      }
    }
    final nodes = _items(doc['nodes'], 128, 'nodes');
    final scenes = _items(doc['scenes'], 1, 'scenes');
    if (nodes.isEmpty || scenes.isEmpty || doc['scene'] != 0) {
      _invalid('scene', 'single nonempty default scene');
    }
    final scene = _fields(scenes.single, ['name', 'nodes'], 'scene');
    final skins = _items(doc['skins'] ?? [], 1, 'skins');
    final joints = <int>{};
    if (skins.isNotEmpty) {
      final skin = _fields(skins.single, [
        'name',
        'inverseBindMatrices',
        'joints',
        'skeleton',
      ], 'skin');
      for (final v in _items(skin['joints'], 64, 'joints')) {
        if (!joints.add(_index(v, nodes, 'joint'))) {
          _invalid('skin', 'distinct joint indices');
        }
      }
      if (joints.isEmpty) _invalid('skin', 'nonempty joint list');
      if (skin.containsKey('skeleton')) {
        _index(skin['skeleton'], nodes, 'skeleton');
      }
      if (skin.containsKey('inverseBindMatrices')) {
        final ibm = _access(skin['inverseBindMatrices'], 'MAT4', [5126], 64);
        if (ibm.count != joints.length) {
          _invalid('inverseBindMatrices', 'one per joint');
        }
      }
    }
    final surface = <String>[];
    for (final raw in _items(doc['materials'] ?? [], 32, 'materials')) {
      final m = _fields(raw, [
        'name',
        'pbrMetallicRoughness',
        'emissiveFactor',
        'doubleSided',
        'alphaMode',
        'alphaCutoff',
      ], 'material');
      final id = _name(m['name'], 'material.name');
      if (surface.contains(id)) _invalid('materials', 'unique names');
      final pbr = _fields(m['pbrMetallicRoughness'] ?? <String, dynamic>{}, [
        'baseColorFactor',
        'metallicFactor',
        'roughnessFactor',
      ], 'pbr');
      final factors = [
        ..._vector(pbr['baseColorFactor'] ?? [1, 1, 1, 1], 4, 'color'),
        ..._vector(m['emissiveFactor'] ?? _zero, 3, 'emissive'),
        ..._vector(
          [
            pbr['metallicFactor'] ?? 1,
            pbr['roughnessFactor'] ?? 1,
            m['alphaCutoff'] ?? .5,
          ],
          3,
          'material factors',
        ),
      ];
      if (factors.any((v) => v < 0 || v > 1) ||
          !['OPAQUE', 'BLEND', 'MASK'].contains(m['alphaMode'] ?? 'OPAQUE') ||
          (m['doubleSided'] ?? false) is! bool) {
        _invalid('material', 'bounded, untextured PBR factors');
      }
      surface.add(id);
    }
    if (!surface.toSet().containsAll(materials)) {
      _invalid('materials', 'names present in model');
    }
    final meshes = _items(doc['meshes'] ?? [], 32, 'meshes');
    final seen = <int>{};
    final names = <int, String>{};
    final ids = <String>{_name(root, 'root')};
    final output = <Json>[];
    var vertices = 0, triangles = 0;
    void visit(int index, String parent, int depth) {
      if (!seen.add(index) || depth > 24) {
        _invalid('nodes', 'unique tree at most 24 levels deep');
      }
      final n = _fields(nodes[index], [
        'name',
        'children',
        'translation',
        'rotation',
        'scale',
        'mesh',
        'skin',
      ], 'node');
      final id = _name(n['name'], 'node.name');
      if (!ids.add(id)) {
        _invalid('nodes', 'unique names distinct from the actor root');
      }
      names[index] = id;
      final skinned = n.containsKey('skin');
      if (skinned) {
        _index(n['skin'], skins, 'node.skin');
        if (!n.containsKey('mesh') ||
            ['translation', 'rotation', 'scale'].any(n.containsKey)) {
          _invalid('skin', 'identity mesh node');
        }
      }
      String? material;
      if (n.containsKey('mesh')) {
        final mesh = _fields(meshes[_index(n['mesh'], meshes, 'mesh')], [
          'name',
          'primitives',
        ], 'mesh');
        final primitives = _items(mesh['primitives'], 1, 'primitives');
        if (primitives.isEmpty) _invalid('mesh', 'one triangle primitive');
        final p = _fields(primitives.single, [
          'attributes',
          'indices',
          'material',
          'mode',
        ], 'primitive');
        if ((p['mode'] ?? 4) != 4) _invalid('mode', 'triangles');
        if (p.containsKey('material')) {
          material = surface[_index(p['material'], surface, 'material')];
        }
        final attr = _fields(p['attributes'], [
          'POSITION',
          'NORMAL',
          if (skinned) ...['JOINTS_0', 'WEIGHTS_0'],
        ], 'attributes');
        final pos = _access(attr['POSITION'], 'VEC3', [5126], 65536);
        vertices += pos.count;
        if (vertices > 65536) _invalid('mesh', '65536 total vertices');
        if (attr.containsKey('NORMAL') &&
            _access(attr['NORMAL'], 'VEC3', [5126], 65536).count != pos.count) {
          _invalid('NORMAL', 'one normal per vertex');
        }
        final indices = _access(p['indices'], 'SCALAR', [
          5121,
          5123,
          5125,
        ], 393216);
        triangles += indices.count ~/ 3;
        if (triangles > 131072 || indices.count % 3 != 0) {
          _invalid('mesh', 'up to 131072 triangles');
        }
        for (var i = 0; i < indices.count; i++) {
          if (indices.get(i, 0) >= pos.count) {
            _invalid('indices', 'vertex in range');
          }
        }
        if (skinned) {
          final j = _access(attr['JOINTS_0'], 'VEC4', [5121, 5123], pos.count);
          final w = _access(attr['WEIGHTS_0'], 'VEC4', [5126], pos.count);
          if (j.count != pos.count || w.count != pos.count) {
            _invalid('skin', 'four influences per vertex');
          }
          for (var i = 0; i < pos.count; i++) {
            var sum = 0.0;
            final assigned = <int>{};
            for (var k = 0; k < 4; k++) {
              final joint = j.get(i, k).toInt(), weight = w.get(i, k);
              if (joint >= joints.length ||
                  weight < 0 ||
                  weight > 1 ||
                  weight > 0 && !assigned.add(joint)) {
                _invalid('skin', 'distinct weighted joint indices in range');
              }
              sum += weight;
            }
            if ((sum - 1).abs() > .0001) _invalid('skin', 'normalized weights');
          }
        }
      }
      output.add({
        'id': id,
        'parent': parent,
        'position': n['translation'] ?? _zero,
        'rotation': n['rotation'] ?? _identity,
        'scale': n['scale'] ?? _ones,
        'joint': joints.contains(index),
        'socket': sockets.contains(id),
        if (material != null && materials.contains(material))
          'material': material,
      });
      for (final child in _items(n['children'] ?? [], 128, 'children')) {
        visit(_index(child, nodes, 'child'), id, depth + 1);
      }
    }

    for (final v in _items(scene['nodes'], 128, 'roots')) {
      visit(_index(v, nodes, 'root'), root, 1);
    }
    if (seen.length != nodes.length ||
        !names.values.toSet().containsAll(sockets)) {
      _invalid('scene', 'all nodes reachable and sockets present');
    }
    final animations = <Json>[];
    var keys = 0;
    for (final raw in _items(doc['animations'] ?? [], 16, 'animations')) {
      final a = _fields(raw, ['name', 'samplers', 'channels'], 'animation');
      final samplers = _items(a['samplers'], 128, 'samplers');
      final channels = <Json>[];
      for (final raw in _items(a['channels'], 128, 'channels')) {
        final c = _fields(raw, ['sampler', 'target'], 'channel');
        final target = _fields(c['target'], ['node', 'path'], 'target');
        final node = _index(target['node'], nodes, 'target.node');
        final path = target['path'];
        if (!['translation', 'rotation', 'scale'].contains(path)) {
          _invalid('path', 'local TRS');
        }
        final sampler = _fields(
          samplers[_index(c['sampler'], samplers, 'sampler')],
          ['input', 'output', 'interpolation'],
          'sampler',
        );
        final input = _access(sampler['input'], 'SCALAR', [5126], 4096);
        final value = _access(
          sampler['output'],
          path == 'rotation' ? 'VEC4' : 'VEC3',
          [5126],
          4096,
        );
        keys += input.count;
        if (keys > 16384 || input.count != value.count) {
          _invalid('animation', 'matching key counts up to 16384 total');
        }
        channels.add({
          'target': names[node],
          'path': path,
          'interpolation': sampler['interpolation'] ?? 'LINEAR',
          'times': [
            for (var i = 0; i < input.count; i++) 1000 * input.get(i, 0),
          ],
          'values': [
            for (var i = 0; i < value.count; i++)
              [for (var k = 0; k < value.width; k++) value.get(i, k)],
          ],
        });
      }
      animations.add({'id': a['name'], 'channels': channels});
    }
    if (used.length != accessors.length) {
      _invalid('accessors', 'all accessors referenced');
    }
    return {
      'nodes': output,
      'animations': animations,
      'sounds': sounds.toList(),
    };
  }

  _Accessor _access(dynamic index, String type, List<int> formats, int max) {
    final i = _index(index, accessors, 'accessor');
    used.add(i);
    final a = _fields(accessors[i], [
      'name',
      'bufferView',
      'byteOffset',
      'count',
      'componentType',
      'type',
      'min',
      'max',
      'normalized',
    ], 'accessor');
    final view = views[_index(a['bufferView'], views, 'bufferView')] as Json;
    final count = _int(a['count'], 1, max, 'accessor.count');
    final format = a['componentType'];
    if (a['type'] != type ||
        format is! int ||
        !formats.contains(format) ||
        (a['normalized'] ?? false) != false) {
      _invalid('accessor', 'unnormalized $type in $formats');
    }
    final width = const {'SCALAR': 1, 'VEC3': 3, 'VEC4': 4, 'MAT4': 16}[type]!;
    for (final f in ['min', 'max']) {
      if (a.containsKey(f)) _vector(a[f], width, 'accessor.$f');
    }
    final size = format == 5121
        ? 1
        : format == 5123
        ? 2
        : 4;
    final stride = (view['byteStride'] ?? width * size) as int;
    final offset = _int(
      a['byteOffset'] ?? 0,
      0,
      view['byteLength'],
      'byteOffset',
    );
    final base = (view['byteOffset'] ?? 0) + offset as int;
    decoded += count * width * 8;
    if (decoded > 16777216 ||
        stride < width * size ||
        base % size != 0 ||
        offset % size != 0 ||
        offset + (count - 1) * stride + width * size > view['byteLength']) {
      _invalid('accessor', 'aligned view within 16 MiB decoded budget');
    }
    final result = _Accessor(data, base, stride, width, count, size, format);
    if (format == 5126) {
      for (var row = 0; row < count; row++) {
        for (var k = 0; k < width; k++) {
          final v = result.get(row, k);
          if (!v.isFinite || v.abs() > 10000) {
            _invalid('accessor', 'finite float within ±10000');
          }
        }
      }
    }
    return result;
  }
}

final class _Accessor {
  _Accessor(
    this.data,
    this.base,
    this.stride,
    this.width,
    this.count,
    this.size,
    this.format,
  );
  final ByteData data;
  final int base, stride, width, count, size, format;
  double get(int i, int k) {
    final address = base + i * stride + k * size;
    return switch (format) {
      5121 => data.getUint8(address).toDouble(),
      5123 => data.getUint16(address, Endian.little).toDouble(),
      5125 => data.getUint32(address, Endian.little).toDouble(),
      _ => data.getFloat32(address, Endian.little),
    };
  }
}
