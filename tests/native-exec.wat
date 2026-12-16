(module
  (import "ashell_v1" "process_spawn" (func $spawn
    (param i32 i32 i32 i32 i32 i32 i32 i32 i32 i32) (result i32)))
  (import "ashell_v1" "process_fd_flags" (func $flags (param i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "proc_exit" (func $exit (param i32)))
  (memory (export "memory") 1)
  (data (i32.const 16) "exec-target")
  (data (i32.const 32) "alias")
  (data (i32.const 48) "two words; $HOME")
  (data (i32.const 64) "REPLACEMENT=after")
  (data (i32.const 96) "\20\00\00\00\05\00\00\00\20\00\00\00\00\00\00\00\30\00\00\00\10\00\00\00")
  (data (i32.const 120) "\40\00\00\00\11\00\00\00")
  (data (i32.const 144) "\10\00\00\00\0b\00\00\00")
  ;; dup2(0, 1)
  (data (i32.const 160) "\01\00\00\00\00\00\00\00\01\00\00\00")
  (func $stock (param $count i32) (result i32)
    (call $spawn (i32.const 16) (i32.const 11) (i32.const 144) (i32.const 1)
      (i32.const 120) (i32.const 1) (i32.const 160) (local.get $count) (i32.const 1) (i32.const 132)))
  (func (export "_start") (local $code i32)
    ;; Only valid streams reach the stock host, which reports ENOENT.
    (if (i32.ne (call $stock (i32.const 0)) (i32.const -44)) (then (call $exit (i32.const 50))))
    (if (i32.ne (call $stock (i32.const 1)) (i32.const -8)) (then (call $exit (i32.const 51))))
    ;; A native child would regain write access through the O_RDWR backing
    ;; descriptor if the restricted guest slot were passed as stdin.
    (i32.store (i32.const 164) (i32.const 3))
    (i32.store (i32.const 168) (i32.const 0))
    (if (i32.ne (call $stock (i32.const 1)) (i32.const -8)) (then (call $exit (i32.const 55))))
    (if (call $flags (i32.const 1) (i32.const 1)) (then (call $exit (i32.const 52))))
    (if (i32.ne (call $stock (i32.const 0)) (i32.const -8)) (then (call $exit (i32.const 53))))
    (if (call $flags (i32.const 1) (i32.const 0)) (then (call $exit (i32.const 54))))
    (local.set $code (call $spawn (i32.const 16) (i32.const 11) (i32.const 96) (i32.const 3)
        (i32.const 120) (i32.const 1) (i32.const 0) (i32.const 0) (i32.const 5) (i32.const 132)))
    ;; Any return to this guest after successful admission is a failure.
    (call $exit (i32.sub (i32.const 100) (local.get $code)))))
