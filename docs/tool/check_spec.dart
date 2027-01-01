import 'dart:convert';
import 'dart:io';

import '../../packages/devolve_publishing/lib/wasm_abi.dart';

/// Verify the documented zero-opinion wire protocol against the hub source.
bool checkSpec(Directory docs) {
  final repo = docs.parent;
  String read(String path) => File('${repo.path}/$path').readAsStringSync();
  final spec =
      jsonDecode(read('docs/public/spec/sessions-protocol.json'))
          as Map<String, Object?>;
  final problems = <String>[];

  final frames = (spec['frames'] as List? ?? []).cast<Map<String, Object?>>();
  if (frames.length != 1 || frames.single['lane'] != 'binary (opcode 0x02)') {
    problems.add('spec.frames must document the single binary game lane');
  }
  const fields = ['name', 'direction', 'handledBy', 'lane', 'when', 'fields'];
  for (final frame in frames) {
    for (final field in fields) {
      if (!frame.containsKey(field)) {
        problems.add("frame ${frame['name'] ?? '?'} lacks '$field'");
      }
    }
  }

  final sources = spec['sources'] as Map?;
  for (final key in ['hub', 'authority', 'slotMask', 'clock', 'wasmAbi']) {
    final path = sources?[key];
    if (path is! String ||
        !File('${repo.path}/$path').existsSync() ||
        read(path).isEmpty) {
      problems.add('spec.sources.$key does not resolve: $path');
    }
  }

  final abi = spec['guestAbi'] as Map?;
  void checkConstants(String group, Map<String, int> expected) {
    final actual = abi?[group] as Map?;
    if (actual?.length != expected.length ||
        expected.entries.any((entry) => actual?[entry.key] != entry.value)) {
      problems.add('spec.guestAbi.$group differs from the generated ABI');
    }
  }

  checkConstants('eventTags', {
    'JOIN': wasmTagJoin,
    'LEAVE': wasmTagLeave,
    'INPUT': wasmTagInput,
    'RECONNECT': wasmTagReconnect,
    'HTTP_RESULT': wasmTagHttpResult,
  });
  checkConstants('stepFlags', {
    'SEND': wasmFlagSend,
    'SEND_BATCH': wasmFlagSendBatch,
    'WRITE_RECORDS': wasmFlagWriteRecords,
    'CHECKPOINT_BYTES': wasmFlagCheckpointBytes,
    'WAKE': wasmFlagWake,
    'HTTP_REQUEST': wasmFlagHttpRequest,
  });
  final stepHeader = abi?['stepHeader'] as Map?;
  if (stepHeader?['bytes'] != devolveStepHeaderSize ||
      stepHeader?['alignment'] != wasmStepHeaderAlignment) {
    problems.add('spec.guestAbi.stepHeader differs from the generated ABI');
  }
  final envelope = abi?['envelopeHeader'] as Map?;
  if (envelope?['bytes'] != wasmEnvelopeHeaderSize ||
      envelope?['alignment'] != wasmEnvelopeAlignment) {
    problems.add('spec.guestAbi.envelopeHeader differs from the generated ABI');
  }
  final event = abi?['eventHeader'] as Map?;
  if (event?['bytes'] != wasmEventHeaderSize ||
      event?['alignment'] != wasmEventAlignment) {
    problems.add('spec.guestAbi.eventHeader differs from the generated ABI');
  }

  // Zero-opinion kernel invariant: WorldInstance must never synthesize or
  // intercept JSON control frames by 'type'.
  final hubText = read(
    'packages/devolve_realtime/lib/src/client/world_instance.dart',
  );
  final forbidden = [
    RegExp(r"\[\s*'type'\s*\]"),
    RegExp(r"'type'\s*:\s*'\w+'"),
    RegExp(r'"type"\s*:\s*"\w+"'),
  ];
  for (final pattern in forbidden) {
    if (pattern.hasMatch(hubText)) {
      problems.add(
        'WorldInstance must not parse or synthesize JSON type frames (matched ${pattern.pattern})',
      );
    }
  }

  final closeCodes = spec['closeCodes'] as List? ?? [];
  if (closeCodes.isEmpty) problems.add('closeCodes is empty');
  if (problems.isNotEmpty) {
    stderr.writeln('Protocol check failed:\n  - ${problems.join('\n  - ')}');
    return false;
  }
  stdout.writeln(
    'Binary game frame, guest ABI constants, and ${closeCodes.length} close codes verified.',
  );
  return true;
}

void main() {
  final docs = File.fromUri(Platform.script).parent.parent;
  if (!checkSpec(docs)) exit(1);
}
