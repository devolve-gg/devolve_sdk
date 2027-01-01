(module
  (memory (export "memory") 1)
  (func (export "alloc") (param i32) (result i32) (i32.const 512))

  ;; Return [u64 now_ms, packed event batch] as the raw binary payload.
  ;; If the batch is a single 9-byte INPUT starting with 'W' (0x57), also set
  ;; FLAG_WAKE (0x10) with wake_at_ms = u64_le(payload[1..9]).
  (func (export "on_step")
    (param $tick i32) (param $now_ms i64) (param $events i32) (param $len i32)
    (result i32)
    (local $flags i32)
    (local $wake i64)
    (local.set $flags (i32.const 1)) ;; SEND
    (local.set $wake (i64.const 0))
    (if (i32.eq (local.get $len) (i32.const 24))
      (then
        (if (i32.and
              (i32.eq (i32.load8_u (local.get $events)) (i32.const 3))
              (i32.and
                (i32.eq (i32.load16_u (i32.add (local.get $events) (i32.const 2))) (i32.const 9))
                (i32.eq (i32.load8_u (i32.add (local.get $events) (i32.const 8))) (i32.const 0x57))))
          (then
            (local.set $flags (i32.const 17)) ;; FLAG_SEND | FLAG_WAKE
            (local.set $wake (i64.load align=1 (i32.add (local.get $events) (i32.const 9))))))))
    (i64.store (i32.const 504) (local.get $now_ms))
    (i32.store (i32.const 32) (local.get $flags))
    (i32.store (i32.const 36) (i32.const 0))
    (i32.store (i32.const 40) (i32.const 504))
    (i32.store (i32.const 44) (i32.add (i32.const 8) (local.get $len)))
    (i32.store (i32.const 48) (i32.const 0))
    (i32.store (i32.const 52) (i32.const 0))
    (i64.store (i32.const 56) (i64.const -1))
    (i64.store (i32.const 64) (i64.const 0))
    (i64.store (i32.const 72) (local.get $wake))
    (i32.const 32))

  ;; Return the final u64 timestamp as a checkpoint.
  (func (export "on_close") (param $now_ms i64) (result i32)
    (i64.store (i32.const 504) (local.get $now_ms))
    (i32.store (i32.const 32) (i32.const 8)) ;; CHECKPOINT_BYTES
    (i32.store (i32.const 36) (i32.const 0))
    (i32.store (i32.const 40) (i32.const 0))
    (i32.store (i32.const 44) (i32.const 0))
    (i32.store (i32.const 48) (i32.const 504))
    (i32.store (i32.const 52) (i32.const 8))
    (i64.store (i32.const 56) (i64.const 0))
    (i64.store (i32.const 64) (i64.const 0))
    (i64.store (i32.const 72) (i64.const 0))
    (i32.const 32)))
