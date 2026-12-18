(module
  (import "ashell_v1" "process_spawn_at"
    (func $spawn (param i32 i32 i32 i32 i32 i32 i32 i32 i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "proc_exit" (func $exit (param i32)))
  (memory (export "memory") 1)
  (data (i32.const 16) "child.wasm")
  (data (i32.const 32) "\10\00\00\00\0a\00\00\00")
  (data (i32.const 40) "created")
  (data (i32.const 48) "missing/input")
  ;; OPEN 7 with WRONLY | CREAT | EXCL, then OPEN 8 with RDONLY.
  (data (i32.const 64) "\28\00\00\00\07\00\00\00\00\50\00\10\80\01\00\00")
  (data (i32.const 80) "\30\00\00\00\0d\00\00\00\00\00\00\04\00\00\00\00")
  (data (i32.const 96) "\06\00\00\00\40\00\00\00\07\00\00\00")
  (data (i32.const 108) "\06\00\00\00\50\00\00\00\08\00\00\00")
  (func $run (param $size i32) (param $count i32) (result i32)
    (call $spawn (i32.const 0x7fffffff) (i32.const 16) (local.get $size)
      (i32.const 32) (i32.const 1) (i32.const 0) (i32.const 0)
      (i32.const 96) (local.get $count) (i32.const 128)))
  (func (export "_start")
    (i32.store (i32.const 128) (i32.const -1))
    ;; Looking up "child" fails before any side effect. Only "child.wasm" exists.
    (if (i32.ne (call $run (i32.const 5) (i32.const 0x80000002)) (i32.const -44))
      (then (call $exit (i32.const 81))))
    ;; Once the image is found, the second open fails with tagged ENOENT.
    (if (i32.ne (call $run (i32.const 10) (i32.const 0x80000002)) (i32.const -65580))
      (then (call $exit (i32.const 82))))
    ;; An untagged call sees plain EEXIST from the first open.
    (if (i32.ne (call $run (i32.const 10) (i32.const 2)) (i32.const -20))
      (then (call $exit (i32.const 83))))
    (if (i32.ne (i32.load (i32.const 128)) (i32.const -1))
      (then (call $exit (i32.const 84))))))
