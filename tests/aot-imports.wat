(module
  (import "ashell_v1" "process_has_cwd" (func $cwd (result i32)))
  (import "wasi_snapshot_preview1" "fd_seek" (func $seek (param i32 i64 i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "proc_exit" (func $exit (param i32)))
  (func (export "_start")
    call $cwd
    i32.const 1
    i32.ne
    if
      i32.const 1
      call $exit
      unreachable
    end
    i32.const -1
    i64.const 0xf123456789abcdef
    i32.const 2
    i32.const 28
    call $seek
    i32.const 0xf0000025
    i32.ne
    if
      i32.const 2
      call $exit
      unreachable
    end
    i32.const 37
    call $exit
    unreachable))
