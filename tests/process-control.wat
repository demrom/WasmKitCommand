;; SPDX-License-Identifier: 0BSD
(module
  (import "ashell_v1" "process_control" (func $control (param i32 i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "proc_exit" (func $exit (param i32)))
  (memory (export "memory") 1)
  (func (export "_start")
    (if (i32.ne (call $control (i32.const 0) (i32.const 0) (i32.const 0)) (i32.const 17))
      (then (call $exit (i32.const 81))))
    (if (i32.ne (call $control (i32.const 3) (i32.const 42) (i32.const 0)) (i32.const -71))
      (then (call $exit (i32.const 82))))
    (if (i32.ne (call $control (i32.const 1) (i32.const 0) (i32.const 0)) (i32.const 16))
      (then (call $exit (i32.const 83))))))
