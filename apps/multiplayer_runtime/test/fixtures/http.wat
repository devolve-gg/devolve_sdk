(module
  (memory (export "memory") 1)
  (func (export "alloc") (param i32) (result i32) i32.const 2048)
  (data (i32.const 128) "{\"id\":7,\"method\":\"GET\",\"url\":\"https://api.example.org/\"}")
  (func (export "on_step") (param i32 i64) (param $events i32) (param $length i32) (result i32)
    (if (i32.eqz (local.get $length)) (then (return (i32.const 0))))
    (if (i32.eq (i32.load8_u (local.get $events)) (i32.const 5))
      (then
        ;; Relay the HTTP_RESULT payload to the test client.
        (i32.store (i32.const 32) (i32.const 1))
        (i32.store (i32.const 40) (i32.add (local.get $events) (i32.const 8)))
        (i32.store (i32.const 44) (i32.load16_u offset=2 (local.get $events)))
        (i64.store (i32.const 56) (i64.const -1)))
      (else
        (i32.store (i32.const 32) (i32.const 32))
        (i32.store (i32.const 40) (i32.const 128))
        (i32.store (i32.const 44) (i32.const 56))))
    i32.const 32))
