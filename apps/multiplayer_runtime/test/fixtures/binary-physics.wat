(module
  (memory (export "memory") 1)
  ;; Static records JSON for WRITE_RECORDS (offset 128, length 79):
  (data (i32.const 128) "[{\"collection\":\"com.example.physics.finish\",\"rkey\":\"r1\",\"value\":{\"done\":true}}]")
  (func (export "alloc") (param i32) (result i32)
    (i32.const 512))
  ;; State slab at 96..112 (16 bytes): [f32 x, f32 y, i32 last_slot, i32 tick]
  (func (export "on_restore") (param $ptr i32) (param $len i32)
    (if (i32.ge_u (local.get $len) (i32.const 16))
      (then
        (i64.store (i32.const 96) (i64.load (local.get $ptr)))
        (i64.store (i32.const 104) (i64.load (i32.add (local.get $ptr) (i32.const 8)))))))
  (func (export "on_step") (param $tick i32) (param $now_ms i64) (param $ptr i32) (param $len i32) (result i32)
    (local $off i32)
    (local $tag i32)
    (local $slot i32)
    (local $rec_len i32)
    (local $rec_ptr i32)
    (local $flags i32)
    (local $rptr i32)
    (local $rlen i32)
    (local $targets i64)
    (local $kicks i64)
    (local.set $flags (i32.const 1)) ;; SEND
    (local.set $targets (i64.const -1))
    (local.set $kicks (i64.const 0))
    (block $done
      (loop $next
        (br_if $done (i32.gt_u (i32.add (local.get $off) (i32.const 8)) (local.get $len)))
        (local.set $tag (i32.load8_u (i32.add (local.get $ptr) (local.get $off))))
        (local.set $slot (i32.load8_u (i32.add (local.get $ptr) (i32.add (local.get $off) (i32.const 1)))))
        (local.set $rec_len (i32.load16_u (i32.add (local.get $ptr) (i32.add (local.get $off) (i32.const 2)))))
        (br_if $done (i32.gt_u (i32.add (i32.add (local.get $off) (i32.const 8)) (local.get $rec_len)) (local.get $len)))
        (local.set $rec_ptr (i32.add (local.get $ptr) (i32.add (local.get $off) (i32.const 8))))
        ;; JOIN (1)
        (if (i32.eq (local.get $tag) (i32.const 1))
          (then (i32.store (i32.const 104) (local.get $slot))))
        ;; INPUT (3) — binary frame
        (if (i32.eq (local.get $tag) (i32.const 3))
          (then
            (i32.store (i32.const 104) (local.get $slot))
            (if (i32.eq (local.get $rec_len) (i32.const 4))
              (then
                ;; Raw 4-byte f32 dx input -> x += dx, emit CHECKPOINT_BYTES (0x08)
                (f32.store (i32.const 96) (f32.add (f32.load (i32.const 96)) (f32.load (local.get $rec_ptr))))
                (local.set $flags (i32.const 9))
                (local.set $rptr (i32.const 96))
                (local.set $rlen (i32.const 16)))
              (else
                ;; 2-byte control: [0x01, target_slot] -> unicast to target_slot
                ;;                 [0x02, target_slot] -> kick target_slot
                (if (i32.eq (local.get $rec_len) (i32.const 2))
                  (then
                    (if (i32.eq (i32.load8_u (local.get $rec_ptr)) (i32.const 1))
                      (then
                        (local.set $targets
                          (i64.shl
                            (i64.const 1)
                            (i64.extend_i32_u (i32.sub (i32.load8_u (i32.add (local.get $rec_ptr) (i32.const 1))) (i32.const 1)))))))
                    (if (i32.eq (i32.load8_u (local.get $rec_ptr)) (i32.const 2))
                      (then
                        (local.set $kicks
                          (i64.or
                            (local.get $kicks)
                            (i64.shl
                              (i64.const 1)
                              (i64.extend_i32_u (i32.sub (i32.load8_u (i32.add (local.get $rec_ptr) (i32.const 1))) (i32.const 1))))))))))))))
        ;; One-byte INPUT command 0x03 writes the finish record.
        (if (i32.and (i32.eq (local.get $tag) (i32.const 3))
                     (i32.eq (local.get $rec_len) (i32.const 1)))
          (then
            (if (i32.eq (i32.load8_u (local.get $rec_ptr)) (i32.const 3))
              (then
                (local.set $flags (i32.const 5))
                (local.set $rptr (i32.const 128))
                (local.set $rlen (i32.const 79))))))
        (local.set $off (i32.and (i32.add (i32.add (local.get $off) (i32.const 15)) (local.get $rec_len)) (i32.const -8)))
        (br $next)))
    (i32.store (i32.const 108) (local.get $tick))
    ;; 48-byte DevolveStepHeader at 32
    (i32.store (i32.const 32) (local.get $flags))
    (i32.store (i32.const 36) (i32.const 0))
    (i32.store (i32.const 40) (i32.const 96))
    (i32.store (i32.const 44) (i32.const 16))
    (i32.store (i32.const 48) (local.get $rptr))
    (i32.store (i32.const 52) (local.get $rlen))
    (i64.store (i32.const 56) (local.get $targets))
    (i64.store (i32.const 64) (local.get $kicks))
    (i64.store (i32.const 72) (i64.const 0))
    (i32.const 32))
  (func (export "on_close") (param $now_ms i64) (result i32)
    (i32.store (i32.const 32) (i32.const 8)) ;; CHECKPOINT_BYTES
    (i32.store (i32.const 36) (i32.const 0))
    (i32.store (i32.const 40) (i32.const 0))
    (i32.store (i32.const 44) (i32.const 0))
    (i32.store (i32.const 48) (i32.const 96))
    (i32.store (i32.const 52) (i32.const 16))
    (i64.store (i32.const 56) (i64.const 0))
    (i64.store (i32.const 64) (i64.const 0))
    (i64.store (i32.const 72) (i64.const 0))
    (i32.const 32)))
