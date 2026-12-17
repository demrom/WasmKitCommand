;; SPDX-License-Identifier: 0BSD
(module
  (@custom "dylink.0" "\01\04\04\02\00\00")
  (import "env" "memory" (memory 1))
  (import "env" "__indirect_function_table" (table 1 funcref))
  (import "env" "__memory_base" (global $base i32))
  (data (global.get $base) "\28\00\00\00")
  (func (export "\ef\bf\bd") (result i32) i32.const 0)
  (func (export "next") (result i32)
    (i32.store (global.get $base) (i32.add (i32.load (global.get $base)) (i32.const 1)))
    (i32.load (global.get $base))))
