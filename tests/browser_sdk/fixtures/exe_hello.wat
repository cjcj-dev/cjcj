;; wasm32-js "exe" fixture: stdout, stderr, UTF-8 split across two writes, exit code 0
(module
  (import "cj" "write" (func $write (param i32 i32 i32) (result i32)))
  (memory (export "memory") 1)
  (data (i32.const 16) "hello from fixture\n")
  (data (i32.const 48) "warn: stderr line\n")
  ;; U+4F60 (E4 BD A0) split 2+1 bytes, then newline
  (data (i32.const 80) "\e4\bd")
  (data (i32.const 96) "\a0\0a")
  (func (export "_start")
    (drop (call $write (i32.const 1) (i32.const 16) (i32.const 19)))
    (drop (call $write (i32.const 2) (i32.const 48) (i32.const 18)))
    (drop (call $write (i32.const 1) (i32.const 80) (i32.const 2)))
    (drop (call $write (i32.const 1) (i32.const 96) (i32.const 2)))))
