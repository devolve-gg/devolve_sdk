import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_publishing/wasm_abi.dart';
import 'package:devolve_multiplayer_runtime/src/wasm_ipc.dart';
import 'package:test/test.dart';

void main() {
  final vectors =
      jsonDecode(
            File('test/fixtures/wasm_wire_vectors.json').readAsStringSync(),
          )
          as Map<String, dynamic>;
  Uint8List bytes(String name) {
    final hex = vectors[name] as String;
    return Uint8List.fromList([
      for (var i = 0; i < hex.length; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ]);
  }

  test('guest event and envelope batches match the shared wire vectors', () {
    final events = bytes('events');
    final eventView = ByteData.sublistView(events);
    final eventCopy = ByteData(events.length);
    var offset = 0;
    for (final (tag, slot, ageUs, payload) in [
      (wasmTagInput, 0, 0, utf8.encode('{"x":1}')),
      (wasmTagInput, 64, 1234567, utf8.encode('é')),
      (wasmTagLeave, 64, 0xffffffff, <int>[]),
      (wasmTagReconnect, 8, 1, <int>[]),
    ]) {
      final header = (
        tag: tag,
        slot: slot,
        length: payload.length,
        ageUs: ageUs,
      );
      final start = offset + wasmEventHeaderSize;
      expect(readWasmEventHeader(eventView, offset), header);
      expect(events.sublist(start, start + payload.length), payload);
      writeWasmEventHeader(eventCopy, header, offset);
      eventCopy.buffer.asUint8List().setAll(start, payload);
      offset += wasmEventStride(payload.length);
    }
    expect(offset, events.length);
    expect(eventCopy.buffer.asUint8List(), events);

    final envelopes = bytes('envelopes');
    final envelopeView = ByteData.sublistView(envelopes);
    final envelopeCopy = ByteData(envelopes.length);
    offset = 0;
    for (final (lo, hi, payload) in [
      (1, 0x80000000, [0, 255, 127]),
      (0x05060708, 0x01020304, utf8.encode('é')),
    ]) {
      final header = (
        targetsLo: lo,
        targetsHi: hi,
        reserved: 0,
        length: payload.length,
      );
      final start = offset + wasmEnvelopeHeaderSize;
      expect(readWasmEnvelopeHeader(envelopeView, offset), header);
      expect(envelopes.sublist(start, start + payload.length), payload);
      writeWasmEnvelopeHeader(envelopeCopy, header, offset);
      envelopeCopy.buffer.asUint8List().setAll(start, payload);
      offset += wasmEnvelopeStride(payload.length);
    }
    expect(offset, envelopes.length);
    expect(envelopeCopy.buffer.asUint8List(), envelopes);
  });

  test('guest step header and IPC frames match the shared wire vectors', () {
    final out = bytes('envelopes');
    const records = [0xde, 0xad, 0xbe, 0xef];
    final step = (
      flags: wasmFlagSendBatch | wasmFlagCheckpointBytes | wasmFlagWake,
      reserved: 0,
      outPtr: 0x100,
      outLen: out.length,
      recordsPtr: 0x200,
      recordsLen: records.length,
      targetsMaskLo: 0x89abcdef,
      targetsMaskHi: 0x01234567,
      kickMaskLo: 2,
      kickMaskHi: 0x80000001,
      wakeAtMsLo: 0x5a75d3e3,
      wakeAtMsHi: 0x1a2,
    );
    expect(
      readDevolveStepHeader(ByteData.sublistView(bytes('stepHeader'))),
      step,
    );
    final stepCopy = ByteData(devolveStepHeaderSize);
    writeDevolveStepHeader(stepCopy, step);
    expect(stepCopy.buffer.asUint8List(), bytes('stepHeader'));

    final events = bytes('events');
    final request = bytes('request');
    final reqFrame = (
      kind: wasmFrameStepReq,
      length: wasmStepRequestHeaderSize + events.length,
    );
    // 1,796,814,000,123 ms since the Unix epoch.
    const req = (
      instanceId: 0xfedcba98,
      tick: -2,
      nowMsLo: 0x5a75cffb,
      nowMsHi: 0x1a2,
    );
    final reqView = ByteData.sublistView(request);
    expect(readWasmFrameHeader(reqView), reqFrame);
    expect(readWasmStepRequestHeader(reqView, wasmFrameHeaderSize), req);
    final eventStart = wasmFrameHeaderSize + wasmStepRequestHeaderSize;
    expect(request.sublist(eventStart), events);
    final reqCopy = ByteData(request.length);
    writeWasmFrameHeader(reqCopy, reqFrame);
    writeWasmStepRequestHeader(reqCopy, req, wasmFrameHeaderSize);
    reqCopy.buffer.asUint8List().setAll(eventStart, events);
    expect(reqCopy.buffer.asUint8List(), request);

    final reply = bytes('reply');
    final replyFrame = (
      kind: wasmFrameStepReply,
      length: wasmStepReplyHeaderSize + out.length + records.length,
    );
    final header = (
      status: wasmStepStatusOk,
      flags: step.flags,
      reserved: step.reserved,
      outLen: step.outLen,
      recordsLen: step.recordsLen,
      targetsMaskLo: step.targetsMaskLo,
      targetsMaskHi: step.targetsMaskHi,
      kickMaskLo: step.kickMaskLo,
      kickMaskHi: step.kickMaskHi,
      wakeAtMsLo: step.wakeAtMsLo,
      wakeAtMsHi: step.wakeAtMsHi,
    );
    final replyView = ByteData.sublistView(reply);
    expect(readWasmFrameHeader(replyView), replyFrame);
    expect(readWasmStepReplyHeader(replyView, wasmFrameHeaderSize), header);
    final outStart = wasmFrameHeaderSize + wasmStepReplyHeaderSize;
    expect(reply.sublist(outStart, outStart + out.length), out);
    expect(reply.sublist(outStart + out.length), records);
    final replyCopy = ByteData(reply.length);
    writeWasmFrameHeader(replyCopy, replyFrame);
    writeWasmStepReplyHeader(replyCopy, header, wasmFrameHeaderSize);
    replyCopy.buffer.asUint8List().setAll(outStart, [...out, ...records]);
    expect(replyCopy.buffer.asUint8List(), reply);
  });
}
