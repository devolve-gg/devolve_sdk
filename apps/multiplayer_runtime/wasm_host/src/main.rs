#[allow(dead_code)]
#[path = "../../../../packages/devolve_wasm_abi/abi.rs"]
mod abi;
mod guest;
#[allow(dead_code)]
mod ipc;
mod sandbox;

use abi::{TAG_INPUT, WasmEventHeader, event_stride};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use guest::{Guest, Modules, RULES_FUEL, STEP_FUEL, WasmRequirements};
use ipc::*;
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    io::{self, Read, Write},
    time::{SystemTime, UNIX_EPOCH},
};
use wasmtime::{Result, bail, ensure};

const DEFAULT_MAX_INSTANCES: usize = 64;
const HARD_MAX_INSTANCES: usize = 1024;

enum FrameRead {
    Eof,
    Frame { kind: u8, payload: Vec<u8> },
    Invalid(String),
}

fn parse_max_instances(args: impl IntoIterator<Item = String>) -> usize {
    let mut iter = args.into_iter().skip(1);
    while let Some(arg) = iter.next() {
        if arg == "--max-instances" {
            if let Some(raw) = iter.next() {
                if let Ok(parsed) = raw.parse::<usize>() {
                    return parsed.clamp(1, HARD_MAX_INSTANCES);
                }
            }
        }
    }
    DEFAULT_MAX_INSTANCES
}

fn main() -> Result<()> {
    let max_instances = parse_max_instances(std::env::args());
    let mut modules = Modules::new()?;
    // Install once, after initializing the engine but before reading any IPC
    // bytes. A failed filter must never fall back to an unrestricted child.
    sandbox::install()?;
    let mut instances = HashMap::new();
    let stdin = io::stdin();
    let mut reader = io::BufReader::new(stdin.lock());
    loop {
        match read_frame(&mut reader)? {
            FrameRead::Eof => break,
            FrameRead::Invalid(message) => {
                send_json(&json!({"type": "error", "message": message}))?;
            }
            FrameRead::Frame { kind, payload } => match kind {
                FRAME_JSON => {
                    let reply = match serde_json::from_slice::<Value>(&payload) {
                        Ok(message) => {
                            match dispatch_json(
                                &mut modules,
                                &mut instances,
                                max_instances,
                                &message,
                            ) {
                                Ok(value) => json!({"type": "result", "value": value}),
                                Err(error) => {
                                    json!({"type": "error", "message": error.to_string()})
                                }
                            }
                        }
                        Err(error) => {
                            json!({"type": "error", "message": format!("Invalid JSON frame: {error}")})
                        }
                    };
                    send_json(&reply)?;
                }
                FRAME_STEP_REQ => match dispatch_step(&mut instances, &payload) {
                    Ok(out) => send_step_reply(
                        out.flags,
                        STEP_STATUS_OK,
                        out.targets_mask,
                        out.kick_mask,
                        out.wake_at_ms,
                        &out.output,
                        &out.records,
                    )?,
                    Err(error) => {
                        let msg = error.to_string();
                        send_step_reply(0, STEP_STATUS_ERROR, 0, 0, 0, msg.as_bytes(), &[])?;
                    }
                },
                _ => {
                    send_json(&json!({"type": "error", "message": "Unknown frame type"}))?;
                }
            },
        }
    }
    Ok(())
}

fn pack_single_input_batch(payload: &[u8]) -> Result<Vec<u8>> {
    ensure!(
        payload.len() <= u16::MAX as usize,
        "Input exceeds u16 limit"
    );
    let mut batch = vec![0u8; event_stride(payload.len())];
    let header = WasmEventHeader {
        tag: TAG_INPUT,
        slot: 0, // Stateless evaluation uses slot zero.
        length: payload.len() as u16,
        age_us: 0,
    };
    let start = WasmEventHeader::SIZE;
    batch[..start].copy_from_slice(&header.encode());
    batch[start..start + payload.len()].copy_from_slice(payload);
    Ok(batch)
}

fn host_now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

fn dispatch_json(
    modules: &mut Modules,
    instances: &mut HashMap<u64, Guest>,
    max_instances: usize,
    message: &Value,
) -> Result<Value> {
    let now_ms = || {
        message["nowMs"]
            .as_i64()
            .unwrap_or_else(|| host_now_ms() as i64)
    };
    let instance_id = || {
        message["instance"]
            .as_u64()
            .ok_or_else(|| wasmtime::Error::msg("Missing instance ID"))
    };
    match message["type"].as_str() {
        Some("sandbox") => Ok(json!(sandbox::PROFILE)),
        Some("validate") => {
            let bytes = module_bytes(message)?;
            let requirements = match message["profile"].as_str() {
                Some("standard") | Some("world") => WasmRequirements::Standard,
                Some("deterministic") => WasmRequirements::Deterministic,
                _ => bail!("Unknown module profile"),
            };
            modules.get(&bytes, requirements)?;
            Ok(Value::Null)
        }
        Some("run") => {
            let requirements = if message["deterministic"].as_bool() == Some(true) {
                WasmRequirements::Deterministic
            } else {
                WasmRequirements::Standard
            };
            let (module, cold) = modules.get(&module_bytes(message)?, requirements)?;
            let mut guest = Guest::new(&module)?;
            let input_bytes = serde_json::to_vec(&message["input"])?;
            let batch = pack_single_input_batch(&input_bytes)?;
            let out = guest.step(0, now_ms(), &batch, RULES_FUEL)?;
            let result = if out.output.is_empty() {
                Value::Null
            } else {
                serde_json::from_slice(&out.output)?
            };
            Ok(json!({"result": result, "cold": cold}))
        }
        Some("open-instance") => {
            let id = instance_id()?;
            ensure!(
                instances.len() < max_instances && !instances.contains_key(&id),
                "Instance limit reached"
            );
            let (module, _) = modules.get(&module_bytes(message)?, WasmRequirements::Standard)?;
            let rules = match message.get("http") {
                Some(value) => serde_json::from_value(value.clone())?,
                None => Vec::new(),
            };
            let mut guest = Guest::with_http_rules(&module, rules)?;
            if let Some(text) = message["init"].as_str() {
                let bytes = STANDARD.decode(text)?;
                guest.init(&bytes)?;
            }
            instances.insert(id, guest);
            Ok(Value::Null)
        }
        Some("restore-instance") => {
            let id = instance_id()?;
            let Some(guest) = instances.get_mut(&id) else {
                bail!("Unknown instance");
            };
            let text = message["data"]
                .as_str()
                .ok_or_else(|| wasmtime::Error::msg("Missing restore data"))?;
            let bytes = STANDARD.decode(text)?;
            guest.restore(&bytes)?;
            Ok(Value::Null)
        }
        Some("close-instance") => {
            let id = instance_id()?;
            if let Some(mut guest) = instances.remove(&id) {
                if let Ok(out) = guest.close(now_ms(), STEP_FUEL) {
                    return Ok(json!({
                        "flags": out.flags,
                        "records": STANDARD.encode(&out.records),
                    }));
                }
            }
            Ok(json!({"flags": 0, "records": ""}))
        }
        _ => bail!("Unknown host command"),
    }
}

fn dispatch_step(instances: &mut HashMap<u64, Guest>, payload: &[u8]) -> Result<guest::StepOutput> {
    let header = WasmStepRequestHeader::decode(payload)
        .ok_or_else(|| wasmtime::Error::msg("Truncated step request"))?;
    let events = &payload[WasmStepRequestHeader::SIZE..];
    let Some(guest) = instances.get_mut(&u64::from(header.instance_id)) else {
        bail!("Unknown instance");
    };
    guest.step(header.tick, header.now_ms as i64, events, STEP_FUEL)
}

fn module_bytes(message: &Value) -> Result<Vec<u8>> {
    let text = message["module"]
        .as_str()
        .ok_or_else(|| wasmtime::Error::msg("Missing worker module"))?;
    Ok(STANDARD.decode(text)?)
}

fn read_frame<R: Read>(reader: &mut R) -> io::Result<FrameRead> {
    let mut bytes = [0; WasmFrameHeader::SIZE];
    let (kind_byte, length_bytes) = bytes.split_last_mut().unwrap();
    match reader.read_exact(length_bytes) {
        Ok(()) => {}
        Err(err) if err.kind() == io::ErrorKind::UnexpectedEof => return Ok(FrameRead::Eof),
        Err(err) => return Err(err),
    }
    reader.read_exact(std::slice::from_mut(kind_byte))?;
    let header = WasmFrameHeader::decode(&bytes).unwrap();
    let payload_len = header.length as usize;
    if payload_len > MAX_FRAME {
        let mut remaining = payload_len;
        let mut scratch = [0u8; 4096];
        while remaining > 0 {
            let chunk = remaining.min(scratch.len());
            reader.read_exact(&mut scratch[..chunk])?;
            remaining -= chunk;
        }
        return Ok(FrameRead::Invalid("Invalid host frame".to_string()));
    }
    let mut payload = vec![0u8; payload_len];
    reader.read_exact(&mut payload)?;
    Ok(FrameRead::Frame {
        kind: header.kind,
        payload,
    })
}

fn send_frame(kind: u8, payload: &[u8]) -> Result<()> {
    let mut output = io::stdout().lock();
    write_frame(&mut output, kind, payload)?;
    output.flush()?;
    Ok(())
}

fn write_frame(output: &mut impl Write, kind: u8, payload: &[u8]) -> io::Result<()> {
    let header = WasmFrameHeader {
        length: payload.len() as u32,
        kind,
    };
    output.write_all(&header.encode())?;
    output.write_all(payload)
}

fn send_json(message: &Value) -> Result<()> {
    let bytes = serde_json::to_vec(message)?;
    send_frame(FRAME_JSON, &bytes)
}

fn send_step_reply(
    flags: u8,
    status: u8,
    targets_mask: u64,
    kick_mask: u64,
    wake_at_ms: u64,
    output: &[u8],
    records: &[u8],
) -> Result<()> {
    let header = WasmStepReplyHeader {
        flags,
        status,
        reserved: 0,
        out_len: output.len() as u32,
        records_len: records.len() as u32,
        targets_mask,
        kick_mask,
        wake_at_ms,
    };
    let mut payload = Vec::with_capacity(WasmStepReplyHeader::SIZE + output.len() + records.len());
    payload.extend_from_slice(&header.encode());
    payload.extend_from_slice(output);
    payload.extend_from_slice(records);
    send_frame(FRAME_STEP_REPLY, &payload)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    fn encode_frame(kind: u8, payload: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(WasmFrameHeader::SIZE + payload.len());
        write_frame(&mut out, kind, payload).unwrap();
        out
    }

    #[test]
    fn stateless_run_accepts_a_pinned_epoch_and_zero_age_input() -> Result<()> {
        let bytes = wat::parse_str(
            r#"(module
                (memory (export "memory") 1)
                (data (i32.const 128) "true")
                (func (export "alloc") (param i32) (result i32) i32.const 256)
                (func (export "on_step") (param $tick i32) (param $now i64)
                    (param $ptr i32) (param $len i32) (result i32)
                    (if (i32.ne (local.get $tick) (i32.const 0)) (then unreachable))
                    (if (i64.ne (local.get $now) (i64.const 1796814000123)) (then unreachable))
                    ;; INPUT tag 3, slot 0, two-byte "{}" payload.
                    (if (i32.ne (i32.load (local.get $ptr)) (i32.const 0x00020003)) (then unreachable))
                    (if (i32.ne (i32.load offset=4 (local.get $ptr)) (i32.const 0)) (then unreachable))
                    (i32.store (i32.const 32) (i32.const 1))
                    (i32.store (i32.const 40) (i32.const 128))
                    (i32.store (i32.const 44) (i32.const 4))
                    (i32.const 32)))"#,
        )?;
        let result = dispatch_json(
            &mut Modules::new()?,
            &mut HashMap::new(),
            DEFAULT_MAX_INSTANCES,
            &json!({
                "type": "run",
                "module": STANDARD.encode(bytes),
                "rules": true,
                "nowMs": 1_796_814_000_123u64,
                "input": {},
            }),
        )?;
        assert_eq!(result["result"], true);
        Ok(())
    }

    #[test]
    fn guest_and_ipc_codecs_match_shared_wire_vectors() {
        use abi::*;

        let vectors: Value =
            serde_json::from_str(include_str!("../../test/fixtures/wasm_wire_vectors.json"))
                .unwrap();
        let bytes = |name: &str| {
            let hex = vectors[name].as_str().unwrap();
            (0..hex.len())
                .step_by(2)
                .map(|offset| u8::from_str_radix(&hex[offset..offset + 2], 16).unwrap())
                .collect::<Vec<_>>()
        };

        let events = bytes("events");
        let mut event_copy = vec![0; events.len()];
        let mut offset = 0;
        for (tag, slot, age_us, payload) in [
            (TAG_INPUT, 0, 0, br#"{"x":1}"#.as_slice()),
            (TAG_INPUT, 64, 1_234_567, "é".as_bytes()),
            (TAG_LEAVE, 64, u32::MAX, &[]),
            (TAG_RECONNECT, 8, 1, &[]),
        ] {
            let header = WasmEventHeader::decode(&events[offset..]).unwrap();
            assert_eq!(
                (
                    header.tag,
                    header.slot,
                    header.age_us,
                    header.length as usize
                ),
                (tag, slot, age_us, payload.len())
            );
            let start = offset + WasmEventHeader::SIZE;
            let end = start + payload.len();
            assert_eq!(&events[start..end], payload);
            event_copy[offset..start].copy_from_slice(&header.encode());
            event_copy[start..end].copy_from_slice(payload);
            offset += event_stride(payload.len());
        }
        assert_eq!(offset, events.len());
        assert_eq!(event_copy, events);
        let stateless = br#"{"x":1}"#;
        assert_eq!(
            pack_single_input_batch(stateless).unwrap(),
            events[..event_stride(stateless.len())]
        );

        let envelopes = bytes("envelopes");
        let mut envelope_copy = vec![0; envelopes.len()];
        offset = 0;
        for (targets, payload) in [
            (0x8000_0000_0000_0001, [0, 255, 127].as_slice()),
            (0x0102_0304_0506_0708, "é".as_bytes()),
        ] {
            let header = WasmEnvelopeHeader::decode(&envelopes[offset..]).unwrap();
            assert_eq!(
                (header.targets, header.length as usize, header.reserved),
                (targets, payload.len(), 0)
            );
            let start = offset + WasmEnvelopeHeader::SIZE;
            let end = start + payload.len();
            assert_eq!(&envelopes[start..end], payload);
            envelope_copy[offset..start].copy_from_slice(&header.encode());
            envelope_copy[start..end].copy_from_slice(payload);
            offset += envelope_stride(payload.len());
        }
        assert_eq!(offset, envelopes.len());
        assert_eq!(envelope_copy, envelopes);

        let records = [0xde, 0xad, 0xbe, 0xef];
        let flags = FLAG_SEND_BATCH | FLAG_CHECKPOINT_BYTES | FLAG_WAKE;
        let step_bytes = bytes("stepHeader");
        let step = DevolveStepHeader::decode(&step_bytes).unwrap();
        assert_eq!((step.flags, step.reserved), (flags, 0));
        assert_eq!(
            (step.out_ptr, step.out_len as usize),
            (0x100, envelopes.len())
        );
        assert_eq!(
            (step.records_ptr, step.records_len as usize),
            (0x200, records.len())
        );
        assert_eq!(step.targets_mask, 0x0123_4567_89ab_cdef);
        assert_eq!(step.kick_mask, 0x8000_0001_0000_0002);
        assert_eq!(step.wake_at_ms, 1_796_814_001_123);
        assert_eq!(step.encode().as_slice(), step_bytes);

        let request = bytes("request");
        let FrameRead::Frame { kind, payload } = read_frame(&mut request.as_slice()).unwrap()
        else {
            panic!("expected a step request");
        };
        assert_eq!(kind, FRAME_STEP_REQ);
        let header = WasmStepRequestHeader::decode(&payload).unwrap();
        assert_eq!(
            (header.instance_id, header.tick, header.now_ms),
            (0xfedc_ba98, -2, 1_796_814_000_123)
        );
        assert_eq!(payload[WasmStepRequestHeader::SIZE..], events);
        let mut request_copy = header.encode().to_vec();
        request_copy.extend_from_slice(&events);
        assert_eq!(encode_frame(FRAME_STEP_REQ, &request_copy), request);

        let reply = bytes("reply");
        let FrameRead::Frame { kind, payload } = read_frame(&mut reply.as_slice()).unwrap() else {
            panic!("expected a step reply");
        };
        assert_eq!(kind, FRAME_STEP_REPLY);
        let header = WasmStepReplyHeader::decode(&payload).unwrap();
        assert_eq!(
            (header.flags as u32, header.status, header.reserved),
            (flags, STEP_STATUS_OK, 0)
        );
        assert_eq!(
            (header.targets_mask, header.kick_mask, header.wake_at_ms),
            (step.targets_mask, step.kick_mask, step.wake_at_ms)
        );
        assert_eq!(
            (header.out_len, header.records_len),
            (step.out_len, step.records_len)
        );
        let start = WasmStepReplyHeader::SIZE;
        let end = start + header.out_len as usize;
        assert_eq!(payload[start..end], envelopes);
        assert_eq!(payload[end..], records);
        let mut reply_copy = header.encode().to_vec();
        reply_copy.extend_from_slice(&envelopes);
        reply_copy.extend_from_slice(&records);
        assert_eq!(encode_frame(FRAME_STEP_REPLY, &reply_copy), reply);
    }

    #[test]
    fn binary_frame_reader_resyncs_after_oversized_frame() {
        let mut data = encode_frame(FRAME_JSON, &vec![b'a'; MAX_FRAME + 1024]);
        data.extend_from_slice(&encode_frame(
            FRAME_JSON,
            br#"{"type":"close-instance","instance":7}"#,
        ));
        let mut stream = Cursor::new(data);

        assert!(matches!(
            read_frame(&mut stream).unwrap(),
            FrameRead::Invalid(_)
        ));
        match read_frame(&mut stream).unwrap() {
            FrameRead::Frame { kind, payload } => {
                assert_eq!(kind, FRAME_JSON);
                let val: Value = serde_json::from_slice(&payload).unwrap();
                assert_eq!(val["instance"], 7);
            }
            _ => panic!("expected framing to resync after oversized frame"),
        }
        assert!(matches!(read_frame(&mut stream).unwrap(), FrameRead::Eof));
    }

    #[test]
    fn parses_and_clamps_max_instances_flag() {
        assert_eq!(parse_max_instances(["bin".into()]), DEFAULT_MAX_INSTANCES);
        assert_eq!(
            parse_max_instances(["bin".into(), "--max-instances".into(), "128".into()]),
            128
        );
        assert_eq!(
            parse_max_instances(["bin".into(), "--max-instances".into(), "0".into()]),
            1
        );
        assert_eq!(
            parse_max_instances(["bin".into(), "--max-instances".into(), "99999".into()]),
            HARD_MAX_INSTANCES
        );
    }

    #[test]
    fn wat_fixtures_match_compiled_wasm_binaries() -> Result<()> {
        let mut modules = Modules::new()?;
        let fixtures_dir =
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../test/fixtures");
        let update = std::env::var_os("UPDATE_WASM_FIXTURES").is_some();
        for name in [
            "counter",
            "echo",
            "float-result",
            "http",
            "binary-physics",
            "timing",
        ] {
            let wat_path = fixtures_dir.join(format!("{name}.wat"));
            let wasm_path = fixtures_dir.join(format!("{name}.wasm"));
            let compiled = wat::parse_file(&wat_path)?;
            modules.get(&compiled, WasmRequirements::Standard)?;
            if update {
                std::fs::write(&wasm_path, &compiled)?;
            } else {
                let existing = std::fs::read(&wasm_path)?;
                assert_eq!(
                    compiled, existing,
                    "{name}.wasm is out of sync with {name}.wat (run with UPDATE_WASM_FIXTURES=1)"
                );
            }
        }
        Ok(())
    }
}
