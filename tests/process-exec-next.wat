(module
  (import "ashell_v1" "process_control" (func $poll (param i32 i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "proc_exit" (func $exit (param i32)))
  (memory (export "memory") 1)
  (func (export "_start")
    (if (call $poll (i32.const 12) (i32.const 0) (i32.const 0))
      (then (call $exit (i32.const 107))))))
