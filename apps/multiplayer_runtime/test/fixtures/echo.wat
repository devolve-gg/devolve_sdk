(module
  (memory (export "memory") 1)
  (data (i32.const 128) "null")
  (global $restored_len (mut i32) (i32.const 0))
  (func (export "alloc") (param i32) (result i32)
    (i32.const 2048))
  ;; Copy init/restored bytes into offset 1024..1024+len
  (func $load_seed (param $ptr i32) (param $len i32)
    (local $i i32)
    (global.set $restored_len (local.get $len))
    (block $done
      (loop $copy
        (br_if $done (i32.ge_u (local.get $i) (local.get $len)))
        (i32.store8
          (i32.add (i32.const 1024) (local.get $i))
          (i32.load8_u (i32.add (local.get $ptr) (local.get $i))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $copy))))
  (export "on_init" (func $load_seed))
  (export "on_restore" (func $load_seed))
  ;; Drain packed batch and echo the last event's payload (or restored bytes if empty batch).
  ;; On RECONNECT(4), unicast restored/default bytes to the reconnecting slot only.
  (func (export "on_step") (param $tick i32) (param $now_ms i64) (param $ptr i32) (param $len i32) (result i32)
    (local $off i32)
    (local $tag i32)
    (local $slot i32)
    (local $rec_len i32)
    (local $last_ptr i32)
    (local $last_len i32)
    (local $targets i64)
    (local.set $last_ptr (i32.const 128))
    (local.set $last_len (i32.const 4))
    (local.set $targets (i64.const -1))
    (if (i32.gt_u (global.get $restored_len) (i32.const 0))
      (then
        (local.set $last_ptr (i32.const 1024))
        (local.set $last_len (global.get $restored_len))))
    (block $done
      (loop $next
        (br_if $done (i32.gt_u (i32.add (local.get $off) (i32.const 8)) (local.get $len)))
        (local.set $tag (i32.load8_u (i32.add (local.get $ptr) (local.get $off))))
        (local.set $slot (i32.load8_u (i32.add (local.get $ptr) (i32.add (local.get $off) (i32.const 1)))))
        (local.set $rec_len (i32.load16_u (i32.add (local.get $ptr) (i32.add (local.get $off) (i32.const 2)))))
        (br_if $done (i32.gt_u (i32.add (i32.add (local.get $off) (i32.const 8)) (local.get $rec_len)) (local.get $len)))
        (if (i32.eq (local.get $tag) (i32.const 4))
          (then
            (if (i32.gt_u (local.get $slot) (i32.const 0))
              (then
                (local.set $targets (i64.shl (i64.const 1) (i64.extend_i32_u (i32.sub (local.get $slot) (i32.const 1)))))))))
        (if (i32.gt_u (local.get $rec_len) (i32.const 0))
          (then
            (local.set $last_ptr (i32.add (local.get $ptr) (i32.add (local.get $off) (i32.const 8))))
            (local.set $last_len (local.get $rec_len))))
        (local.set $off (i32.and (i32.add (i32.add (local.get $off) (i32.const 15)) (local.get $rec_len)) (i32.const -8)))
        (br $next)))
    (i32.store (i32.const 32) (i32.const 1)) ;; SEND
    (i32.store (i32.const 36) (i32.const 0))
    (i32.store (i32.const 40) (local.get $last_ptr))
    (i32.store (i32.const 44) (local.get $last_len))
    (i32.store (i32.const 48) (i32.const 0))
    (i32.store (i32.const 52) (i32.const 0))
    (i64.store (i32.const 56) (local.get $targets))
    (i64.store (i32.const 64) (i64.const 0))
    (i64.store (i32.const 72) (i64.const 0))
    (i32.const 32)))
