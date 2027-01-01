import 'dart:typed_data';
import 'package:devolve_core/devolve_core.dart' show DesignTool;
import 'package:devolve_realtime/client.dart' show AgentToolContent;
import 'clip.dart';
import 'draft.dart';

const _string = {'type': 'string'};
const _write = {
  'session': _string,
  'slot': _string,
  'expectedRevision': {'type': 'integer', 'minimum': 0},
  'requestId': _string,
};
const _times = {
  'type': 'array',
  'items': {'type': 'number'},
  'minItems': 1,
  'maxItems': 32,
};
const _operations = {
  'type': 'array',
  'maxItems': 64,
  'items': {
    'type': 'object',
    'required': ['op'],
    'properties': {
      'op': {
        'enum': [
          'setKeyValue',
          'moveKey',
          'insertKey',
          'replaceKey',
          'deleteKey',
          'addTrack',
          'removeTrack',
          'addEvent',
          'removeEvent',
          'retime',
          'setNative',
          'rename',
          'reset',
        ],
      },
      'track': {},
      'native': {},
      'key': {},
      'event': {},
      'replacement': {'type': 'object'},
      'value': {},
      't': {'type': 'integer'},
      'durationMs': {'type': 'integer'},
      'id': _string,
    },
  },
};

/// The host owns the rehearsal lifecycle. Preview callbacks must be silent.
/// The optional capture callback must settle each frame and restore the stage.
List<DesignTool> animationDesignTools(
  AnimationDraft? Function() current, {
  required bool Function() active,
  required void Function(String action, double timeMs) preview,
  Future<Uint8List> Function(List<double> times)? storyboard,
}) {
  DesignTool tool(
    String name,
    String description,
    Json fields, {
    List<String> required = const [],
  }) {
    return DesignTool(
      name: 'animation_$name',
      description: description,
      inputSchema: {
        'type': 'object',
        'properties': fields,
        'required': required,
        'additionalProperties': false,
      },
      handler: (args) async {
        final d = current();
        if (!active() || d == null || d.closed) {
          return {'code': 'session_expired'};
        }
        if (args.keys.any((k) => !fields.containsKey(k)) ||
            !required.every(args.containsKey)) {
          return {'code': 'invalid_arguments'};
        }
        final rev = d.revision;
        final info = {'session': d.session, 'slot': d.slot, 'revision': rev};
        final clip = d.clip;
        final rig = d.rig;
        final end = clip.durationMs;
        double time(dynamic v) {
          if (v is! num || !v.isFinite || v < 0 || v > end) {
            throw AnimationProblem('timeMs', '0..$end');
          }
          return v.toDouble();
        }

        List<double> times(int max, int count) {
          if (!args.containsKey('times')) {
            return [for (var i = 0; i < count; i++) end * i / (count - 1)];
          }
          final raw = args['times'];
          if (raw is! List || raw.isEmpty || raw.length > max) {
            throw AnimationProblem('times', '1..$max local sample times');
          }
          return raw.map(time).toList();
        }

        try {
          switch (name) {
            case 'capabilities':
              return {
                ...info,
                'versions': [2],
                'channels': rig == null
                    ? AnimationClip.channels
                    : AnimationClip.articulatedChannels,
                if (rig != null) ...{
                  'profiles': ['articulated'],
                  'silentAudio': true,
                  'sampleTargetLimit': 8,
                },
                'units': 'binding units, ms, degrees',
                'limits': d.limits.toJson(),
                'preview': ['numeric', if (storyboard != null) 'png'],
                'publication': false,
                'fallback': 'skip optional effects',
              };
            case 'scene':
              final offset = args['offset'] ?? 0;
              if (offset is! int ||
                  offset < 0 ||
                  offset > (rig?.nodes.length ?? 0)) {
                return {'code': 'invalid_offset'};
              }
              final page = rig?.nodes.values.skip(offset).take(32).toList();
              return {
                ...info,
                'targets': [
                  ...d.bindings.keys,
                  if (page != null)
                    for (final n in page) n.id,
                ],
                if (rig != null) ...{
                  'nodes': [for (final node in page!) node.toJson()],
                  if (offset + page.length < rig.nodes.length)
                    'nextOffset': offset + page.length,
                  'sockets': rig.sockets.toList(),
                  'animations': rig.animations.toList(),
                  'sounds': rig.sounds.toList(),
                },
                'effects': d.effects.toList(),
              };
            case 'get':
              return {
                ...info,
                'baseline': d.baseline['id'],
                'document': d.document,
                'dirty': d.dirty,
              };
            case 'patch':
            case 'undo':
            case 'redo':
              return d.request(name, args);
            case 'validate':
              final ops = args['operations'] ?? [];
              if (ops is! List ||
                  ops.length > 64 ||
                  ops.any((op) => op is! Json)) {
                return {'code': 'invalid_operations'};
              }
              return d.validate(List<Json>.from(ops));
            case 'sample':
              num round(double v) => (v * 10000).round() / 10000;
              final selected = args['targets'];
              final ids = [
                ...d.bindings.keys,
                if (rig != null) ...rig.nodes.keys,
              ];
              if (args.containsKey('targets') &&
                  (selected is! List ||
                      selected.isEmpty ||
                      selected.length > 8 ||
                      selected.toSet().length != selected.length ||
                      !selected.every(ids.contains))) {
                return {
                  'code': 'invalid_targets',
                  'expected': '1 to 8 declared targets',
                };
              }
              if (rig != null) {
                final requested = selected == null
                    ? ids.take(4)
                    : List<String>.from(selected);
                final rows = <List>[], active = <Json>[];
                for (final t in times(32, 8)) {
                  final frame = clip.sampleFrame(t);
                  for (final id in requested) {
                    final pose = frame['poses'][id];
                    final world = frame['world'][id] as List<double>;
                    rows.add([
                      round(t),
                      id,
                      ...world.skip(12).map(round).take(3),
                      ...(pose['rotation'] as List<double>).map(round),
                      ...(pose['scale'] as List<double>).map(round),
                      pose['visible'],
                      round(pose['opacity']),
                      round(pose['emissive']),
                    ]);
                  }
                  for (final e in frame['activeEffects']) {
                    active.add({
                      't': round(t),
                      'id': e['id'],
                      'ageMs': round(e['ageMs']),
                    });
                  }
                }
                return {
                  ...info,
                  'columns': [
                    'timeMs',
                    'target',
                    'worldX',
                    'worldY',
                    'worldZ',
                    'qx',
                    'qy',
                    'qz',
                    'qw',
                    'sx',
                    'sy',
                    'sz',
                    'visible',
                    'opacity',
                    'emissive',
                  ],
                  'rows': rows,
                  'activeEffects': active,
                  'events': clip.eventsBetween(
                    -1,
                    end.toDouble(),
                    includeAudio: true,
                  ),
                  if (requested.length < ids.length)
                    'omitted': ids.length - requested.length,
                };
              }
              return {
                ...info,
                'columns': [
                  'timeMs',
                  'target',
                  'x',
                  'y',
                  'z',
                  'sx',
                  'sy',
                  'sz',
                  'pitch',
                  'spin',
                ],
                'rows': [
                  for (final t in times(32, 16))
                    for (final e in clip.sample(t).entries)
                      if (selected == null || selected.contains(e.key))
                        [
                          round(t),
                          e.key,
                          ...e.value.position.map(round),
                          ...e.value.scale.map(round),
                          round(e.value.pitch),
                          round(e.value.spin),
                        ],
                ],
                'events': clip.eventsBetween(-1, end.toDouble()),
              };
            case 'preview':
              final a = args['action'];
              if (!const ['play', 'pause', 'stop', 'seek'].contains(a) ||
                  a == 'seek' && !args.containsKey('timeMs')) {
                return {'code': 'invalid_action'};
              }
              final t = time(args['timeMs'] ?? 0);
              preview(a, t);
              return {...info, 'action': a, 'timeMs': t, 'silent': true};
            case 'template':
              final strength = args['strength'] ?? 1;
              if (strength is! num ||
                  args['template'] is! String ||
                  args['target'] is! String) {
                return {'code': 'invalid_arguments'};
              }
              return d.propose(
                args['template'],
                args['target'],
                strength: strength.toDouble(),
              );
            case 'diff':
              if (args.containsKey('saved') && args['saved'] is! bool) {
                return {'code': 'invalid_arguments'};
              }
              return {...info, 'changed': d.diff(saved: args['saved'] == true)};
            case 'storyboard':
              final frames = times(6, 6);
              final bytes = await storyboard!(frames);
              if (!active() ||
                  current() != d ||
                  rev != d.revision ||
                  d.closed) {
                return {'code': 'capture_cancelled'};
              }
              if (bytes.length > 131072) return {'code': 'image_too_large'};
              return [
                AgentToolContent.json({
                  ...info,
                  'times': frames,
                  'bytes': bytes.length,
                }),
                AgentToolContent.png(bytes),
              ];
          }
        } on AnimationProblem catch (e) {
          return e.toJson();
        }
        throw StateError('Unknown animation tool');
      },
    );
  }

  return [
    tool(
      'capabilities',
      'Discover animation limits, units and preview support.',
      {},
    ),
    tool(
      'scene',
      'List rehearsal targets, effects and up to 32 rig nodes. Use nextOffset to page.',
      {
        'offset': {'type': 'integer', 'minimum': 0},
      },
    ),
    tool(
      'get',
      'Read the selected draft and its session, slot and revision.',
      {},
    ),
    tool(
      'patch',
      'Edit by ID in one transaction. setKeyValue takes track,key,value. moveKey takes track,key,t. On rigs setNative takes native {ref,t} or null.',
      {..._write, 'operations': _operations},
      required: [..._write.keys, 'operations'],
    ),
    tool('validate', 'Check the draft or a proposed batch without editing.', {
      'operations': _operations,
    }),
    tool('sample', 'Return up to 32 numeric poses and exact cue times.', {
      'times': _times,
      'targets': {
        'type': 'array',
        'items': _string,
        'minItems': 1,
        'maxItems': 8,
      },
    }),
    tool(
      'preview',
      'Control silent rehearsal. Seek requires timeMs.',
      {
        'action': {
          'enum': ['play', 'pause', 'stop', 'seek'],
        },
        'timeMs': {'type': 'number'},
      },
      required: ['action'],
    ),
    tool(
      'template',
      'Propose a reusable motion. Review operations before patching.',
      {
        'template': {
          'enum': ['leap', 'dash', 'recoil'],
        },
        'target': _string,
        'strength': {'type': 'number', 'exclusiveMinimum': 0, 'maximum': 3},
      },
      required: ['template', 'target'],
    ),
    tool('diff', 'List changed IDs vs baseline or saved checkpoint.', {
      'saved': {'type': 'boolean'},
    }),
    for (final action in ['undo', 'redo'])
      tool(
        action,
        '$action the most recent eligible agent batch.',
        _write,
        required: _write.keys.toList(),
      ),
    if (storyboard != null)
      tool('storyboard', 'Request one PNG of up to six poses.', {
        'times': {..._times, 'maxItems': 6},
      }),
  ];
}
