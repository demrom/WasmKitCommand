(module
  (import "ashell_v1" "process_chmod_at" (func $chmod (param i32 i32 i32 i32) (result i32)))
  (import "ashell_v1" "process_fchmod" (func $fchmod (param i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "proc_exit" (func $exit (param i32)))
  (memory (export "memory") 1)
  (data (i32.const 16) "marker")
  (func (export "_start")
    ;; Invalid memory must not change the underlying target.
    (if (i32.ne (call $chmod (i32.const 2) (i32.const 65535) (i32.const 6) (i32.const 384)) (i32.const -21))
      (then (call $exit (i32.const 81))))
    (if (i32.ne (call $fchmod (i32.const 99) (i32.const 384)) (i32.const -8))
      (then (call $exit (i32.const 82))))
    ;; The fixture renames the granted cwd before starting the guest.
    (if (call $chmod (i32.const 2147483647) (i32.const 16) (i32.const 6) (i32.const 384))
      (then (call $exit (i32.const 83))))))
