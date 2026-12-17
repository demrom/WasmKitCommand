(module
  (import "ashell_v1" "process_exec_at" (func $exec (param i32 i32 i32 i32 i32 i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "proc_exit" (func $exit (param i32)))
  (memory (export "memory") 1)
  (data (i32.const 16) "next.wasm")
  (data (i32.const 32) "\10\00\00\00\09\00\00\00")
  (func (export "_start")
    ;; Workers predating signal polling return EINVAL for operation 12.
    ;; Replacing an image that never subscribed must still succeed.
    (drop (call $exec (i32.const 2) (i32.const 16) (i32.const 9)
      (i32.const 32) (i32.const 1) (i32.const 0) (i32.const 0)))
    (call $exit (i32.const 110))))
