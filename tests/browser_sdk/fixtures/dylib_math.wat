;; wasm32-js "dylib" fixture with the init entry points the generated glue requires
(module
  (import "wasi_snapshot_preview1" "fd_write" (func $fd_write (param i32 i32 i32 i32) (result i32)))
  (memory (export "memory") 1)
  (data (i32.const 16) "from exported call\n")
  (func (export "__wasm_call_ctors"))
  (func (export "CJ_MRT_CjRuntimeInit"))
  (func (export "CJ_MRT_PreInitializePackage") (param i32))
  (func (export "add_sym") (param i32 i32) (result i32) (i32.add (local.get 0) (local.get 1)))
  (func (export "mul_sym") (param f64 f64) (result f64) (f64.mul (local.get 0) (local.get 1)))
  (func (export "say_sym")
    (i32.store (i32.const 0) (i32.const 16))
    (i32.store (i32.const 4) (i32.const 19))
    (drop (call $fd_write (i32.const 1) (i32.const 0) (i32.const 1) (i32.const 8)))))
