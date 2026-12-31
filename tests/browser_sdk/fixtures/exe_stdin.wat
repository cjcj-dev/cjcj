;; reads up to 16 bytes from stdin and echoes them to stdout
(module
  (import "cj" "write" (func $write (param i32 i32 i32) (result i32)))
  (import "cj" "read" (func $read (param i32 i32 i32) (result i32)))
  (memory (export "memory") 1)
  (func (export "_start")
    (drop (call $write (i32.const 1) (i32.const 64)
      (call $read (i32.const 0) (i32.const 64) (i32.const 16))))))
