use crate::abi::*;
#[cfg(test)]
#[path = "../../../../packages/devolve_wasm_abi/http.rs"]
mod http;
use std::{collections::VecDeque, ops::Range};
use wasmparser::{Validator, WasmFeatures};
use wasmtime::{
    Config, Engine, Error, ExternType, Linker, Memory, Module, Result, Store, StoreLimits,
    StoreLimitsBuilder, TypedFunc, ValType, ensure,
};

const WASM_PAGE_BYTES: usize = 64 * 1024;

pub const STEP_FUEL: u64 = 1_000_000;
pub const RULES_FUEL: u64 = 2_000_000;

const OUTBOUND_FLAGS: u32 = FLAG_SEND | FLAG_SEND_BATCH | FLAG_HTTP_REQUEST;
const ALLOWED_FLAGS: u32 = OUTBOUND_FLAGS | FLAG_WRITE_RECORDS | FLAG_CHECKPOINT_BYTES | FLAG_WAKE;

#[derive(Clone, Copy, PartialEq)]
pub enum WasmRequirements {
    Standard,
    Deterministic,
}

pub struct StepOutput {
    pub flags: u8,
    pub targets_mask: u64,
    pub kick_mask: u64,
    pub wake_at_ms: u64,
    pub output: Vec<u8>,
    pub records: Vec<u8>,
}

pub struct Modules {
    engine: Engine,
    cache: VecDeque<(Vec<u8>, WasmRequirements, Module)>,
}

impl Modules {
    pub fn new() -> Result<Self> {
        let mut config = Config::new();
        config
            .consume_fuel(true)
            // Avoid backing guest memory with file descriptors in the sandbox.
            .memory_init_cow(false)
            .wasm_memory64(false)
            .wasm_multi_memory(false)
            .wasm_relaxed_simd(false)
            .wasm_simd(false)
            .cranelift_nan_canonicalization(true);
        Ok(Self {
            engine: Engine::new(&config)?,
            cache: VecDeque::new(),
        })
    }

    pub fn get(&mut self, binary: &[u8], requirements: WasmRequirements) -> Result<(Module, bool)> {
        ensure!(
            binary.starts_with(b"\0asm") && binary.len() <= MAX_MODULE_BYTES,
            "Invalid worker module"
        );
        if let Some(index) = self
            .cache
            .iter()
            .position(|(bytes, saved, _)| bytes == binary && *saved == requirements)
        {
            let entry = self.cache.remove(index).unwrap();
            let module = entry.2.clone();
            self.cache.push_front(entry);
            return Ok((module, false));
        }
        if requirements == WasmRequirements::Deterministic {
            let features =
                (WasmFeatures::WASM1 | WasmFeatures::SIGN_EXTENSION | WasmFeatures::BULK_MEMORY)
                    - WasmFeatures::FLOATS;
            Validator::new_with_features(features).validate_all(binary)?;
        }
        let module = Module::from_binary(&self.engine, binary)?;
        ensure!(
            module.imports().next().is_none(),
            "Worker modules must have zero host imports"
        );
        let Some(ExternType::Memory(memory)) = module.get_export(MEMORY_EXPORT) else {
            return Err(Error::msg("Worker must export memory"));
        };
        ensure!(
            memory.minimum() <= MAX_MEMORY_PAGES as u64,
            "Worker memory exceeds 8 MiB"
        );
        for &(name, params, results, optional) in FUNCTION_EXPORTS {
            let export = module.get_export(name);
            if export.is_none() && optional {
                continue;
            }
            check_function(export, params, results)?;
        }
        if self.cache.len() >= 8 {
            self.cache.pop_back();
        }
        self.cache
            .push_front((binary.to_vec(), requirements, module.clone()));
        Ok((module, true))
    }
}

fn check_function(export: Option<ExternType>, params: &[u8], results: &[u8]) -> Result<()> {
    let Some(ExternType::Func(function)) = export else {
        return Err(Error::msg("Missing worker ABI function"));
    };
    ensure!(
        matches_types(function.params(), params) && matches_types(function.results(), results),
        "Incompatible worker ABI"
    );
    Ok(())
}

fn matches_types(actual: impl ExactSizeIterator<Item = ValType>, expected: &[u8]) -> bool {
    actual.len() == expected.len()
        && actual
            .zip(expected.iter().copied())
            .all(|types| matches!(types, (ValType::I32, VAL_I32) | (ValType::I64, VAL_I64)))
}

struct State {
    limits: StoreLimits,
}

pub struct Guest {
    http_rules: Vec<(String, String)>,
    store: Store<State>,
    memory: Memory,
    alloc: TypedFunc<AllocParams, AllocResults>,
    on_step: TypedFunc<OnStepParams, OnStepResults>,
    on_init: Option<TypedFunc<OnInitParams, OnInitResults>>,
    on_restore: Option<TypedFunc<OnRestoreParams, OnRestoreResults>>,
    on_close: Option<TypedFunc<OnCloseParams, OnCloseResults>>,
}

impl Guest {
    pub fn new(module: &Module) -> Result<Self> {
        Self::with_http_rules(module, Vec::new())
    }

    pub fn with_http_rules(module: &Module, http_rules: Vec<(String, String)>) -> Result<Self> {
        ensure!(http_rules.len() <= 32, "Too many HTTP destinations");
        for (method, url) in &http_rules {
            ensure!(
                matches!(method.as_str(), "GET" | "POST" | "PUT")
                    && url.starts_with("https://")
                    && url.len() <= 2048,
                "Invalid HTTP grant"
            );
        }
        let engine = module.engine();
        let limits = StoreLimitsBuilder::new()
            .memory_size(MAX_MEMORY_PAGES * WASM_PAGE_BYTES)
            .table_elements(4096)
            .instances(1)
            .tables(1)
            .memories(1)
            .build();
        let mut store = Store::new(engine, State { limits });
        store.limiter(|state| &mut state.limits);
        store.set_fuel(RULES_FUEL)?;
        let linker = Linker::new(engine);
        let instance = linker.instantiate(&mut store, module)?;
        let memory = instance
            .get_memory(&mut store, MEMORY_EXPORT)
            .ok_or_else(|| Error::msg("Missing worker memory"))?;
        let alloc = instance.get_typed_func(&mut store, ALLOC_EXPORT)?;
        let on_step = instance.get_typed_func(&mut store, ON_STEP_EXPORT)?;
        let on_init = instance.get_typed_func(&mut store, ON_INIT_EXPORT).ok();
        let on_restore = instance.get_typed_func(&mut store, ON_RESTORE_EXPORT).ok();
        let on_close = instance.get_typed_func(&mut store, ON_CLOSE_EXPORT).ok();
        Ok(Self {
            http_rules,
            store,
            memory,
            alloc,
            on_step,
            on_init,
            on_restore,
            on_close,
        })
    }

    pub fn init(&mut self, payload: &[u8]) -> Result<()> {
        let Some(on_init) = self.on_init.clone() else {
            return Ok(());
        };
        self.store.set_fuel(STEP_FUEL)?;
        ensure!(
            payload.len() <= MAX_WORLD_EVENT_BYTES,
            "Init payload exceeds limit"
        );
        let ptr = self.write_input(payload)?;
        on_init.call(&mut self.store, (ptr, payload.len() as i32))?;
        Ok(())
    }

    pub fn restore(&mut self, payload: &[u8]) -> Result<()> {
        let Some(on_restore) = self.on_restore.clone() else {
            return Ok(());
        };
        self.store.set_fuel(STEP_FUEL)?;
        ensure!(
            payload.len() <= MAX_MESSAGE_BYTES,
            "Restore payload exceeds limit"
        );
        let ptr = self.write_input(payload)?;
        on_restore.call(&mut self.store, (ptr, payload.len() as i32))?;
        Ok(())
    }

    pub fn step(&mut self, tick: i32, now_ms: i64, events: &[u8], fuel: u64) -> Result<StepOutput> {
        self.store.set_fuel(fuel)?;
        ensure!(
            events.len() <= MAX_MESSAGE_BYTES,
            "Worker input exceeds limit"
        );
        let ptr = self.write_input(events)?;
        ensure!(
            (ptr as usize).is_multiple_of(EVENT_ALIGNMENT),
            "Unaligned event allocation"
        );
        let header_ptr = self
            .on_step
            .call(&mut self.store, (tick, now_ms, ptr, events.len() as i32))?;
        self.read_step_header(header_ptr)
    }

    pub fn close(&mut self, now_ms: i64, fuel: u64) -> Result<StepOutput> {
        let Some(on_close) = self.on_close.clone() else {
            return Ok(StepOutput {
                flags: 0,
                targets_mask: 0,
                kick_mask: 0,
                wake_at_ms: 0,
                output: Vec::new(),
                records: Vec::new(),
            });
        };
        self.store.set_fuel(fuel)?;
        let header_ptr = on_close.call(&mut self.store, now_ms)?;
        let result = self.read_step_header(header_ptr)?;
        ensure!(
            u32::from(result.flags) & FLAG_HTTP_REQUEST == 0,
            "HTTP on close"
        );
        Ok(result)
    }

    fn write_input(&mut self, payload: &[u8]) -> Result<i32> {
        if payload.is_empty() {
            return Ok(0);
        }
        let ptr = self.alloc.call(&mut self.store, payload.len() as i32)?;
        ensure!(ptr > 0, "Guest allocation failed");
        let range = memory_range(
            ptr.into(),
            payload.len() as i64,
            self.memory.data_size(&self.store),
        )?;
        self.memory.write(&mut self.store, range.start, payload)?;
        Ok(ptr)
    }

    fn read_step_header(&self, header_ptr: i32) -> Result<StepOutput> {
        if header_ptr == 0 {
            return Ok(StepOutput {
                flags: 0,
                targets_mask: 0,
                kick_mask: 0,
                wake_at_ms: 0,
                output: Vec::new(),
                records: Vec::new(),
            });
        }
        ensure!(
            header_ptr > 0 && (header_ptr as usize).is_multiple_of(STEP_HEADER_ALIGNMENT),
            "Invalid step header pointer"
        );
        let mem = self.memory.data(&self.store);
        let header_range =
            memory_range(header_ptr.into(), DevolveStepHeader::SIZE as i64, mem.len())?;
        let DevolveStepHeader {
            flags,
            reserved,
            out_ptr,
            out_len,
            records_ptr,
            records_len,
            targets_mask,
            kick_mask,
            wake_at_ms,
        } = DevolveStepHeader::decode(&mem[header_range]).unwrap();

        ensure!(reserved == 0, "Non-zero step header reserved field");
        ensure!((flags & !ALLOWED_FLAGS) == 0, "Unknown step header flags");
        ensure!(
            (flags & OUTBOUND_FLAGS).count_ones() <= 1,
            "Conflicting outbound flags"
        );
        ensure!(
            !((flags & FLAG_WRITE_RECORDS != 0) && (flags & FLAG_CHECKPOINT_BYTES != 0)),
            "Conflicting record flags"
        );
        if flags & FLAG_WAKE == 0 {
            ensure!(wake_at_ms == 0, "Unexpected wake_at_ms without FLAG_WAKE");
        }

        let output = if flags & OUTBOUND_FLAGS != 0 {
            let range = memory_range(out_ptr.into(), out_len.into(), mem.len())?;
            let bytes = &mem[range];
            if flags & FLAG_SEND_BATCH != 0 {
                validate_send_batch(bytes)?;
            }
            if flags & FLAG_HTTP_REQUEST != 0 {
                authorize_http(bytes, &self.http_rules)?
            } else {
                bytes.to_vec()
            }
        } else {
            ensure!(out_len == 0, "Unexpected output length");
            Vec::new()
        };

        let records = if flags & (FLAG_WRITE_RECORDS | FLAG_CHECKPOINT_BYTES) != 0 {
            let range = memory_range(records_ptr.into(), records_len.into(), mem.len())?;
            mem[range].to_vec()
        } else {
            ensure!(records_len == 0, "Unexpected records length");
            Vec::new()
        };

        Ok(StepOutput {
            flags: flags as u8,
            targets_mask,
            kick_mask,
            wake_at_ms,
            output,
            records,
        })
    }
}

fn authorize_http(bytes: &[u8], rules: &[(String, String)]) -> Result<Vec<u8>> {
    ensure!(!rules.is_empty() && bytes.len() <= 16384, "HTTP denied");
    let value: serde_json::Value = serde_json::from_slice(bytes)?;
    let request = value
        .as_object()
        .ok_or_else(|| Error::msg("Invalid HTTP request"))?;
    ensure!(
        request
            .keys()
            .all(|k| matches!(k.as_str(), "id" | "method" | "url" | "body")),
        "Unexpected HTTP field"
    );
    let id = value["id"]
        .as_u64()
        .filter(|n| *n <= u32::MAX as u64)
        .ok_or_else(|| Error::msg("Invalid HTTP id"))?;
    let rule = rules
        .iter()
        .position(|(method, url)| {
            Some(method.as_str()) == value["method"].as_str()
                && Some(url.as_str()) == value["url"].as_str()
        })
        .ok_or_else(|| Error::msg("HTTP destination denied"))?;
    let body = if let Some(body) = request.get("body") {
        let text = body
            .as_str()
            .ok_or_else(|| Error::msg("Invalid HTTP body"))?;
        ensure!(
            rules[rule].0 != "GET" && text.len() <= 8192,
            "Invalid HTTP body"
        );
        Some(text)
    } else {
        None
    };
    Ok(serde_json::to_vec(
        &serde_json::json!({"id":id, "rule":rule, "body":body}),
    )?)
}

fn validate_send_batch(bytes: &[u8]) -> Result<()> {
    let mut offset = 0usize;
    let mut count = 0usize;
    while offset < bytes.len() {
        count += 1;
        ensure!(
            count <= MAX_ENVELOPES_PER_STEP,
            "SEND_BATCH envelope count exceeds limit"
        );
        let header = WasmEnvelopeHeader::decode(&bytes[offset..])
            .ok_or_else(|| Error::msg("Truncated SEND_BATCH envelope header"))?;
        let len = header.length as usize;
        ensure!(header.reserved == 0, "Non-zero SEND_BATCH reserved field");
        let payload_start = offset + WasmEnvelopeHeader::SIZE;
        payload_start
            .checked_add(len)
            .filter(|end| *end <= bytes.len())
            .ok_or_else(|| Error::msg("Truncated SEND_BATCH envelope payload"))?;
        // The payload check bounds len by the capped guest output size.
        offset += envelope_stride(len);
        ensure!(
            offset <= bytes.len(),
            "Unaligned SEND_BATCH envelope padding"
        );
    }
    Ok(())
}

fn memory_range(pointer: i64, length: i64, memory_size: usize) -> Result<Range<usize>> {
    ensure!(
        pointer >= 0 && (0..=MAX_MESSAGE_BYTES as i64).contains(&length),
        "Invalid guest memory range"
    );
    let (start, length) = (pointer as usize, length as usize);
    let end = start
        .checked_add(length)
        .filter(|end| *end <= memory_size)
        .ok_or_else(|| Error::msg("Invalid guest memory range"))?;
    Ok(start..end)
}

#[cfg(test)]
mod tests {
    use super::*;

    use super::http;

    #[test]
    fn room_http_grants_are_instance_local_and_apply_inside_the_guest_boundary() -> Result<()> {
        let url = "https://api.example.com/v1/messages";
        let request = http::post(7, url, r#"{"text":"hello"}"#);
        let encoded: String = request.iter().map(|b| format!("\\{b:02x}")).collect();
        let wasm = wat::parse_str(format!(
            r#"(module
          (memory (export "memory") 1)
          (func (export "alloc") (param i32) (result i32) i32.const 4096)
          (data (i32.const 128) "{encoded}")
          (func $step (export "on_step") (param i32 i64 i32 i32) (result i32)
            (i32.store (i32.const 32) (i32.const 32))
            (i32.store (i32.const 40) (i32.const 128))
            (i32.store (i32.const 44) (i32.const {length}))
            (i32.const 32))
          (func (export "on_close") (param i64) (result i32)
            (call $step (i32.const 0) (i64.const 0) (i32.const 0) (i32.const 0))))"#,
            length = request.len()
        ))?;
        let (module, _) = Modules::new()?.get(&wasm, WasmRequirements::Standard)?;
        let mut granted = Guest::with_http_rules(&module, vec![("POST".into(), url.into())])?;
        let result = granted.step(1, 0, &[], STEP_FUEL)?;
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&result.output)?,
            serde_json::json!({"id":7,"rule":0,"body":"{\"text\":\"hello\"}"})
        );
        assert!(Guest::new(&module)?.step(1, 0, &[], STEP_FUEL).is_err());
        assert!(granted.close(0, STEP_FUEL).is_err());
        assert!(authorize_http(&http::get(8, url), &granted.http_rules).is_err());
        assert!(authorize_http(&http::put(8, url, "{}"), &granted.http_rules).is_err());
        assert!(
            authorize_http(
                &http::post(8, &format!("{url}?extra=1"), "{}"),
                &granted.http_rules
            )
            .is_err()
        );
        Ok(())
    }

    #[test]
    fn http_requests_cannot_supply_authority_or_header_fields() -> Result<()> {
        let url = "https://api.example.org/";
        let rules = vec![("POST".into(), url.into()), ("GET".into(), url.into())];
        let request = serde_json::json!({"id":1,"method":"POST","url":url});
        for key in [
            "rule", "grant", "scope", "headers", "auth", "secret", "module",
        ] {
            let mut invalid = request.clone();
            invalid[key] = serde_json::json!("unexpected");
            assert!(authorize_http(&serde_json::to_vec(&invalid)?, &rules).is_err());
        }
        let with_body = serde_json::json!({"id":2,"method":"GET","url":url,"body":"{}"});
        assert!(authorize_http(&serde_json::to_vec(&with_body)?, &rules).is_err());
        assert!(authorize_http(&http::post(3, url, &"x".repeat(8193)), &rules).is_err());
        assert!(authorize_http(&http::post(4, url, &"x".repeat(8192)), &rules).is_ok());
        Ok(())
    }

    fn minimal_module(memory: u32, body: &str) -> Result<Vec<u8>> {
        Ok(wat::parse_str(format!(
            r#"(module
                (memory (export "memory") {memory})
                (func (export "alloc") (param i32) (result i32) i32.const 64)
                (func (export "on_step") (param i32 i64 i32 i32) (result i32) {body}))"#
        ))?)
    }

    #[test]
    fn stores_are_persistent_and_support_on_init_on_restore_wake_and_on_close() -> Result<()> {
        let mut engine = Modules::new()?;
        let binary = wat::parse_str(
            r#"(module
                (memory (export "memory") 1)
                (global $base (mut i32) (i32.const 0))
                (global $count (mut i32) (i32.const 0))
                (func (export "alloc") (param i32) (result i32) i32.const 256)
                (func (export "on_init") (param $ptr i32) (param $len i32)
                    (global.set $base (i32.load (local.get $ptr)))
                    (global.set $count (global.get $base)))
                (func (export "on_restore") (param $ptr i32) (param $len i32)
                    (global.set $count (i32.add (global.get $base) (i32.load (local.get $ptr)))))
                (func (export "on_step") (param i32) (param $now i64) (param i32 i32) (result i32)
                    (global.set $count (i32.add (global.get $count) (i32.const 1)))
                    (i32.store (i32.const 128) (global.get $count))
                    (i32.store (i32.const 32) (i32.const 17)) ;; FLAG_SEND | FLAG_WAKE
                    (i32.store (i32.const 36) (i32.const 0))
                    (i32.store (i32.const 40) (i32.const 128))
                    (i32.store (i32.const 44) (i32.const 4))
                    (i32.store (i32.const 48) (i32.const 0))
                    (i32.store (i32.const 52) (i32.const 0))
                    (i64.store (i32.const 56) (i64.const 5))
                    (i64.store (i32.const 64) (i64.const 2))
                    (i64.store (i32.const 72) (i64.add (local.get $now) (i64.const 5000)))
                    (i32.const 32))
                (func (export "on_close") (param i64) (result i32)
                    (i32.store (i32.const 128) (global.get $count))
                    (i32.store (i32.const 32) (i32.const 8))
                    (i32.store (i32.const 36) (i32.const 0))
                    (i32.store (i32.const 40) (i32.const 0))
                    (i32.store (i32.const 44) (i32.const 0))
                    (i32.store (i32.const 48) (i32.const 128))
                    (i32.store (i32.const 52) (i32.const 4))
                    (i64.store (i32.const 56) (i64.const 0))
                    (i64.store (i32.const 64) (i64.const 0))
                    (i64.store (i32.const 72) (i64.const 0))
                    (i32.const 32)))"#,
        )?;
        let (module, cold) = engine.get(&binary, WasmRequirements::Standard)?;
        assert!(cold);
        let mut instance = Guest::new(&module)?;
        instance.init(&5i32.to_le_bytes())?;
        instance.restore(&10i32.to_le_bytes())?;
        let out = instance.step(1, 1_796_814_000_123, &[], STEP_FUEL)?;
        assert_eq!(out.flags, (FLAG_SEND | FLAG_WAKE) as u8);
        assert_eq!(out.targets_mask, 5);
        assert_eq!(out.kick_mask, 2);
        assert_eq!(out.wake_at_ms, 1_796_814_005_123);
        assert_eq!(out.output, 16i32.to_le_bytes());
        let closed = instance.close(1_796_814_000_123, STEP_FUEL)?;
        assert_eq!(closed.flags, FLAG_CHECKPOINT_BYTES as u8);
        assert_eq!(closed.records, 16i32.to_le_bytes());

        // Setting wake_at_ms != 0 without FLAG_WAKE must fail validation.
        let unflagged_wake = wat::parse_str(
            r#"(module
                (memory (export "memory") 1)
                (func (export "alloc") (param i32) (result i32) i32.const 256)
                (func (export "on_step") (param i32 i64 i32 i32) (result i32)
                    (i64.store (i32.const 72) (i64.const 999))
                    (i32.const 32)))"#,
        )?;
        let (bad_mod, _) = engine.get(&unflagged_wake, WasmRequirements::Standard)?;
        assert!(Guest::new(&bad_mod)?.step(1, 100, &[], STEP_FUEL).is_err());
        Ok(())
    }

    #[test]
    fn sends_arbitrary_bytes_and_checks_batch_headers() -> Result<()> {
        let mut engine = Modules::new()?;
        let arbitrary_bytes = wat::parse_str(
            r#"(module
                (memory (export "memory") 1)
                (data (i32.const 128) "\ff\fe")
                (func (export "alloc") (param i32) (result i32) i32.const 256)
                (func (export "on_step") (param i32 i64 i32 i32) (result i32)
                    (i32.store (i32.const 32) (i32.const 1))
                    (i32.store (i32.const 40) (i32.const 128))
                    (i32.store (i32.const 44) (i32.const 2))
                    (i64.store (i32.const 56) (i64.const -1))
                    (i32.const 32)))"#,
        )?;
        let (module, _) = engine.get(&arbitrary_bytes, WasmRequirements::Standard)?;
        assert_eq!(
            Guest::new(&module)?
                .step(1, 1_796_814_000_123, &[], STEP_FUEL)?
                .output,
            [0xff, 0xfe]
        );

        let mut batch = Vec::new();
        batch.extend_from_slice(
            &WasmEnvelopeHeader {
                targets: 1,
                length: 3,
                reserved: 0,
            }
            .encode(),
        );
        batch.extend_from_slice(&[0xff, 0xfe, 3, 0, 0, 0, 0, 0]);
        batch.extend_from_slice(
            &WasmEnvelopeHeader {
                targets: 2,
                length: 2,
                reserved: 0,
            }
            .encode(),
        );
        batch.extend_from_slice(b"hi\0\0\0\0\0\0");
        assert!(validate_send_batch(&batch).is_ok());
        assert!(validate_send_batch(&batch[..batch.len() - 1]).is_err());
        batch[12] = 1;
        assert!(validate_send_batch(&batch).is_err());
        Ok(())
    }

    #[test]
    fn profiles_enforce_zero_imports_floats_memory_and_fuel() -> Result<()> {
        let mut engine = Modules::new()?;
        let with_import = wat::parse_str(
            r#"(module
                (import "devolve" "call" (func (param i32 i32 i32 i32 i32 i32) (result i32)))
                (memory (export "memory") 1)
                (func (export "alloc") (param i32) (result i32) i32.const 64)
                (func (export "on_step") (param i32 i64 i32 i32) (result i32) i32.const 0))"#,
        )?;
        assert!(engine.get(&with_import, WasmRequirements::Standard).is_err());
        assert!(engine.get(&with_import, WasmRequirements::Deterministic).is_err());

        let with_float = wat::parse_str(
            r#"(module
                (memory (export "memory") 1)
                (func (export "alloc") (param i32) (result i32) i32.const 64)
                (func (export "on_step") (param i32 i64 i32 i32) (result i32)
                    (drop (f32.const 1.5))
                    i32.const 0))"#,
        )?;
        assert!(engine.get(&with_float, WasmRequirements::Standard).is_ok());
        assert!(engine.get(&with_float, WasmRequirements::Deterministic).is_err());

        assert!(
            engine
                .get(&minimal_module(129, "i32.const 0")?, WasmRequirements::Standard)
                .is_err()
        );
        let (looping, _) = engine.get(
            &minimal_module(1, "(loop br 0) i32.const 0")?,
            WasmRequirements::Standard,
        )?;
        assert!(
            Guest::new(&looping)?
                .step(1, 1_796_814_000_123, &[], STEP_FUEL)
                .is_err()
        );
        Ok(())
    }

    #[test]
    fn requires_i64_timestamps_and_aligned_event_allocations() -> Result<()> {
        let mut engine = Modules::new()?;
        let module = r#"(module
            (memory (export "memory") 1)
            (func (export "alloc") (param i32) (result i32) i32.const 68)
            (func (export "on_step") (param i32 i64 i32 i32) (result i32) i32.const 0)
            (func (export "on_close") (param i64) (result i32) i32.const 0))"#;
        for (original, bad) in [
            ("(param i32 i64 i32 i32)", "(param i32 i32 i32 i32)"),
            ("(param i64)", "(param i32)"),
        ] {
            let binary = wat::parse_str(module.replace(original, bad))?;
            assert!(engine.get(&binary, WasmRequirements::Standard).is_err());
        }
        let (module, _) = engine.get(&wat::parse_str(module)?, WasmRequirements::Standard)?;
        let mut guest = Guest::new(&module)?;
        assert!(guest.step(1, 123, &[], STEP_FUEL).is_ok());
        assert!(guest.step(2, 124, &[0; 8], STEP_FUEL).is_err());
        Ok(())
    }
}
