(module
  (memory (export "memory") 1)
  (func (export "alloc") (param i32) (result i32)
    (i32.const 256))
  (func (export "on_step") (param i32 i64 i32 i32) (result i32)
    (drop (f32.const 1.5))
    (i32.const 0)))
