import 'dart:convert';
import 'clip.dart';

part 'slot.dart';

typedef _Change = ({String before, String after, bool agent, int group});

final class AnimationDraft {
  AnimationDraft({
    required this.session,
    required this.slot,
    required Json baseline,
    Json? document,
    required Map<String, AnimationBinding> bindings,
    Set<String> effects = const {},
    this.limits = const AnimationLimits(),
    this.onChange,
    this.rig,
  }) : bindings = Map.unmodifiable(bindings),
       effects = Set.unmodifiable(effects) {
    _compile(baseline);
    _baseline = jsonEncode(baseline);
    _clip = _compile(document ?? baseline);
    _current = _saved = jsonEncode(document ?? baseline);
  }
  final String session, slot;
  final Map<String, AnimationBinding> bindings;
  final Set<String> effects;
  final AnimationRig? rig;
  final AnimationLimits limits;
  final void Function()? onChange;
  late final String _baseline;
  late String _saved, _current;
  late AnimationClip _clip;
  final _undo = <_Change>[], _redo = <_Change>[];
  final _requests = <String, ({String payload, String response})>{};
  int _revision = 0;
  bool _closed = false;
  bool get closed => _closed;
  int get revision => _revision;
  bool get dirty => _current != _saved;
  Json get document => jsonDecode(_current);
  Json get baseline => jsonDecode(_baseline);
  AnimationClip get clip => _clip;
  void markSaved() {
    if (!_closed) _saved = _current;
  }

  void close() {
    _closed = true;
    _requests.clear();
    _undo.clear();
    _redo.clear();
  }

  AnimationClip _compile(Json d) => AnimationClip.compile(
    d,
    bindings,
    limits: limits,
    effects: effects,
    rig: rig,
  );

  /// Build normal commands. Nothing changes until the caller accepts the batch.
  Json propose(String template, String target, {double strength = 1}) {
    if ((!bindings.containsKey(target) &&
            rig?.nodes.containsKey(target) != true) ||
        !strength.isFinite ||
        strength <= 0 ||
        strength > 3) {
      return _error('invalid_template_parameters');
    }
    final (channel, peak, end) = switch (template) {
      'leap' => ('path.lift', strength, 0.0),
      'dash' => ('path.progress', strength * .9, 1.0),
      'recoil' => ('pitch', -25 * strength, 0.0),
      _ => throw const AnimationProblem('template', 'leap, dash or recoil'),
    };
    final tracks = document['tracks'] as List;
    final previous = tracks
        .where((t) => t['target'] == target && t['channel'] == channel)
        .firstOrNull;
    final id = previous?['id'] ?? 'motion${tracks.length}';
    final stem =
        'auto${tracks.indexWhere((t) => t['id'] == id) + 1}_${tracks.length}';
    final operations = <Json>[
      if (previous != null) {'op': 'removeTrack', 'track': id},
      {
        'op': 'addTrack',
        'track': {
          'id': id,
          'target': target,
          'channel': channel,
          'keys': [
            for (final (i, v) in [0.0, peak, end].indexed)
              {
                'id': '${stem}k$i',
                't': (clip.durationMs * i / 2).round(),
                'value': v,
                'ease': 'smoothstep',
              },
          ],
        },
      },
    ];
    final check = validate(operations);
    if (check['valid'] != true) return check;
    return {
      'revision': revision,
      'channel': channel,
      'replaces': previous?['id'],
      'operations': operations,
    };
  }

  Json edit(List<Json> operations) => _apply('patch', operations, false);
  Json undo() => _apply('undo', [], false);
  Json redo() => _apply('redo', [], false);
  Json validate(List<Json> operations) => _apply('validate', operations, false);

  Json _error(String code) => {'code': code, 'revision': revision};
  Json request(String action, Json input) {
    if (closed || input['session'] != session || input['slot'] != slot) {
      return _error('session_expired');
    }
    final id = input['requestId'];
    if (id is! String ||
        id.isEmpty ||
        id.length > 96 ||
        input['expectedRevision'] is! int ||
        !const ['patch', 'undo', 'redo'].contains(action)) {
      return _error('invalid_request');
    }
    final payload = jsonEncode([action, input]);
    if (utf8.encode(payload).length > limits.bytes + 1024) {
      return _error('request_too_large');
    }
    final previous = _requests[id];
    if (previous != null) {
      return previous.payload == payload
          ? jsonDecode(previous.response)
          : _error('request_id_reused');
    }
    if (input['expectedRevision'] != revision) {
      return {..._error('revision_conflict'), 'refresh': 'animation_get'};
    }
    final ops = input['operations'];
    if (action == 'patch'
        ? (ops is! List || ops.any((op) => op is! Json))
        : ops != null) {
      return _error('invalid_operations');
    }
    final response = _apply(
      action,
      action == 'patch' ? List<Json>.from(ops) : [],
      true,
    );
    if (_requests.length >= 32) _requests.remove(_requests.keys.first);
    _requests[id] = (payload: payload, response: jsonEncode(response));
    return response;
  }

  Json _apply(String action, List<Json> ops, bool agent) {
    if (closed) return _error('session_expired');
    var index = 0;
    late final _Change change;
    late final String next;
    late final AnimationClip compiled;
    try {
      if (action == 'patch' || action == 'validate') {
        if (ops.length > 64 || action == 'patch' && ops.isEmpty) {
          return _error('invalid_operations');
        }
        var candidate = document;
        for (final (i, op) in ops.indexed) {
          index = i;
          candidate = _operate(candidate, op);
        }
        compiled = _compile(candidate);
        next = jsonEncode(candidate);
        if (action == 'validate') {
          return {
            'valid': true,
            'warnings': compiled.warnings,
            'revision': revision,
          };
        }
        if (next == _current) return {'revision': revision, 'changed': []};
        change = (
          before: _current,
          after: next,
          agent: agent,
          group: revision + 1,
        );
        _undo.add(change);
        if (_undo.length > 32) _undo.removeAt(0);
        _redo.clear();
      } else {
        final undoing = action == 'undo';
        final source = undoing ? _undo : _redo;
        if (source.isEmpty || agent && !source.last.agent) {
          return _error('history_unavailable');
        }
        change = source.last;
        next = undoing ? change.before : change.after;
        compiled = _compile(jsonDecode(next));
        source.removeLast();
        (undoing ? _redo : _undo).add(change);
      }
    } on AnimationProblem catch (e) {
      return {...e.toJson(), 'operation': index, 'revision': revision};
    } on Object {
      return {
        ..._error('invalid_operation'),
        'operation': index,
        'expected': 'existing IDs and valid typed arguments',
      };
    }
    final previous = _current;
    _current = next;
    _clip = compiled;
    _revision++;
    final result = {
      'revision': revision,
      'group': change.group,
      'warnings': compiled.warnings,
      'changed': _diff(previous),
    };
    onChange?.call();
    return result;
  }

  Json _operate(Json d, Json op) {
    Json byId(List list, dynamic id) => list.firstWhere((e) => e['id'] == id);
    final tracks = d['tracks'] as List, events = d['events'] as List;
    switch (op['op']) {
      case 'reset':
        return baseline;
      case 'rename':
        d['id'] = op['id'];
      case 'setNative':
        if (rig == null) {
          throw const AnimationProblem('native', 'an enabled rig');
        }
        if (op.containsKey('native') && op['native'] == null) {
          d.remove('native');
        } else {
          d['native'] = op['native'];
        }
      case 'retime':
        final duration = op['durationMs'] as int;
        for (final item in [
          ...events,
          if (d.containsKey("native")) d["native"],
          for (final tr in tracks) ...tr['keys'] as List,
        ]) {
          final t = (item['t'] * duration / d['durationMs']).round();
          if (item.containsKey('durationMs')) {
            item['durationMs'] =
                ((item['t'] + item['durationMs']) * duration / d['durationMs'])
                    .round() -
                t;
          }
          item['t'] = t;
        }
        d['durationMs'] = duration;
      case 'addTrack':
        tracks.add(jsonDecode(jsonEncode(op['track'])));
      case 'removeTrack':
        tracks.remove(byId(tracks, op['track']));
      case 'addEvent':
        events.add(jsonDecode(jsonEncode(op['event'])));
      case 'removeEvent':
        events.remove(byId(events, op['event']));
      case 'insertKey':
      case 'setKeyValue':
      case 'replaceKey':
      case 'deleteKey':
      case 'moveKey':
        final keys = byId(tracks, op['track'])['keys'] as List;
        if (op['op'] == 'insertKey') {
          keys.add(jsonDecode(jsonEncode(op['key'])));
        } else {
          final k = byId(keys, op['key']);
          switch (op['op']) {
            case 'setKeyValue':
              k['value'] = op['value'];
            case 'moveKey':
              k['t'] = op['t'];
            case 'deleteKey':
              keys.remove(k);
            case 'replaceKey':
              keys[keys.indexOf(k)] = {
                ...op['replacement'] as Json,
                'id': k['id'],
              };
          }
        }
        keys.sort((a, b) => a['t'].compareTo(b['t']));
      default:
        throw const AnimationProblem(
          'op',
          'supported command',
          code: 'invalid_operation',
        );
    }
    return d;
  }

  List<String> diff({bool saved = false}) => _diff(saved ? _saved : _baseline);
  List<String> _diff(String from) {
    Map<String, String> flatten(Json d) {
      final parts = <String, String>{
        'id': d['id'],
        if (d.containsKey('native')) 'native': jsonEncode(d['native']),
        'durationMs': d['durationMs'].toString(),
      };
      for (final track in d['tracks']) {
        final id = track['id'];
        parts['track/$id'] = jsonEncode([track['target'], track['channel']]);
        for (final key in track['keys']) {
          parts['track/$id/${key['id']}'] = jsonEncode(key);
        }
      }
      for (final event in d['events']) {
        parts['event/${event['id']}'] = jsonEncode(event);
      }
      return parts;
    }

    final before = flatten(jsonDecode(from)), after = flatten(document);
    return [
      for (final path in {...before.keys, ...after.keys})
        if (before[path] != after[path]) path,
    ];
  }
}
