;; SPDX-License-Identifier: 0BSD
;; Re-enter _start with a saved generation on each indexed rewind.
(module
  (import "ashell_v1" "process_fork" (func $fork (param i32 i32) (result i32)))
  (import "ashell_v1" "process_wait" (func $wait (param i32 i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "proc_exit" (func $exit (param i32)))
  (memory (export "memory") (export "__ashell_fork_v1_memory") 1)
  (global (export "__stack_pointer") (export "__ashell_fork_v1_g0") (mut i32) (i32.const 1024))
  (global $state (mut i32) (i32.const 0))
  (func (export "asyncify_get_state") (result i32) (global.get $state))
  (func (export "asyncify_start_unwind") (param i32) (global.set $state (i32.const 1)))
  (func (export "asyncify_stop_unwind") (global.set $state (i32.const 0)))
  (func (export "asyncify_start_rewind") (param i32) (global.set $state (i32.const 2)))
  (func (export "asyncify_stop_rewind") (global.set $state (i32.const 0)))
  (func (export "_start")
    (local $pid i32)
    (loop $again
      (local.set $pid (call $fork (i32.const 64) (i32.const 128)))
      (if (i32.eq (global.get $state) (i32.const 1)) (then (return)))
      (if (i32.lt_s (local.get $pid) (i32.const 0)) (then (call $exit (i32.const 91))))
      (if (i32.eqz (local.get $pid)) (then
        (if (i32.load (i32.const 300)) (then (call $exit (i32.const 23))))
        (i32.store (i32.const 300) (i32.const 1))
        (br $again)))
      (if (i32.ne (call $wait (local.get $pid) (i32.const 0) (i32.const 320)) (local.get $pid))
        (then (call $exit (i32.const 92))))
      (if (i32.load (i32.const 300))
        (then
          (if (i32.ne (i32.load (i32.const 320)) (i32.const 5888)) (then (call $exit (i32.const 93))))
          (call $exit (i32.const 47))))
      (if (i32.ne (i32.load (i32.const 320)) (i32.const 12032)) (then (call $exit (i32.const 94)))))))
