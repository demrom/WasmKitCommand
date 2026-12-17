# WasmKit Command

This is a small repository, built around WasmKit, in order to create a framework that calls a "wasmkit" command.



## Terminal bridge

Programs that draw full-screen interfaces need the window size and direct key input, which WASI does not provide. The command links two imports from module `ashell_v1` (declared in `include/ashell.h`):

- `tty_size(uint32_t size[2])` writes columns and rows, read from `COLUMNS` and `LINES` (80x24 when unset). There is no resize event; poll it.
- `tty_raw(int32_t enabled)` switches direct keyboard input on or off. It is switched off when the program ends, by exit, Ctrl-C or a trap.

Both return a negative WASI errno on failure (`-59` when stdin is not a terminal). Test on macOS with Xcode and Swift 6.3 or newer:

```sh
bash tests/tty-bridge.sh /private/tmp/wasmkit-tty
```

It builds the command against a stand-in for `ios_system`, runs `tests/tty-bridge/tty.c` on a pty and checks the pty's terminal mode before, during and after each run.

## Cooperative worker checkpoints

On iOS, the pinned WasmKit engine can call the embedding worker's optional `herdr_worker_guest_checkpoint` when entering an implemented Preview 1 host call and `herdr_worker_guest_wait_readable` before an ordinary platform `read`. The readable wait does not cover positional reads or synthetic terminal reads. These hooks let a worker pause a guest at a supported boundary without suspending the worker itself. An embedder that does not export the hooks keeps the existing behavior.

To check the hooks on Simulator, compile `tests/worker-checkpoint.wat` with `wasm-tools parse`. Build `tests/worker-checkpoint.m` for the Simulator against `ios_system.framework` and `WasmKitCommand.framework` with `-fobjc-arc -Wl,-export_dynamic -Wl,-rpath,@executable_path/Frameworks`. Place both frameworks beside the executable in `Frameworks/`, then run the executable with the compiled guest path using `xcrun simctl spawn`. The test feeds stdin through a pipe. Without the engine hooks it exits 66 and prints `preview1=0 read=0`; with both hooks it exits 0 and reports a nonzero Preview 1 count and one read checkpoint.

## Inherited descriptors

A host can transfer open descriptors to the normal `wasmkit` entry point. The optional `herdr_worker_take_process_capabilities` hook returns an array of three-int records (native FD, guest slot, flags) and a malloc-owned trailer describing directory slots and their guest labels. The command frees any returned trailer, even on error, and takes ownership of descriptor records only on success. Without the capability hook or a worker grant, ordinary commands keep their existing stdio and preopens.

The trailer uses little-endian signed 32-bit fields. The optional first pair `(-1, -2)` marks a complete table; omitted slots stay closed. The pair `(-1, -1)` keeps the standard streams but suppresses default preopens. Each remaining record contains a directory slot and either `-1` (not a preopen) or the byte count of a NUL-terminated UTF-8 guest label. Directory slots below 3 are allowed only in complete tables. Labels are not reopened as native paths. With a complete table, both terminal imports return `-59` (`ENOTTY`) without accessing the host's default streams.

On macOS, use Swift 6.3 or newer and `wasm-tools` to check the normal command with the command-host shim:

```sh
bash tests/worker-descriptors.sh "$(mktemp -d)"
```

## Load a Wasm library in the interpreter

The interpreter exposes two optional `ashell_v1` functions. Use them only with trusted wasm32 libraries built for the command. A library shares the command's memory, function table and privileges. There is no native library lookup.

* `library_open(bytes, length) -> handle` takes the contents of a guest file. The command exports `memory`, `malloc` and a growable `__indirect_function_table`. The interpreter reserves space, links the module, then calls `__wasm_apply_data_relocs` and `__wasm_call_ctors` if present.
* `library_symbol(handle, name, length) -> index` looks up an exported function by its UTF-8 name. It reuses a nonzero table index for the same function or allocates one if needed. Keep the index for subsequent calls.

All arguments and results are i32. Zero indicates a refused request or a missing function. A malformed module, missing import or failed initializer can trap the command. Libraries live until the process exits or replaces its image. Nested loads during initialization are unsupported.

This supports LLVM's `dylink.0` memory info subsection, `env` exports and `GOT.mem` references to data in the executable. The interpreter retains at most 64 libraries and 4 MiB of module bytes and placement records in total. The existing checkpoint size limit still applies. With libraries loaded, an `ASW1` checkpoint stores a `DLK1` block before the snapshot. The child relinks the recorded bytes at the same offsets before restoring the parent's state. Commands without libraries retain the original layout.

To test in an indexed worker, build both fixtures with `wasm-tools parse` and pass the compiled library on standard input.

```sh
wasm-tools parse tests/library.wat -o library.wasm
wasm-tools parse tests/library-fork.wat -o library-fork.wasm
wasmkit library-fork.wasm < library.wasm
```

The test exits with status 0 if the parent and child both get 42 from the same saved function pointer after fork. The guest clears the original library buffer before taking the snapshot.

## Native exec in an indexed worker

When a forked command calls exec, the process overlay tries a held WASI image first. For a registered native command it calls `process_spawn` with flag `0x04` set and no file actions (5 for a name lookup, 4 for a path). The worker must provide `ashell_worker_stage_native_exec`. The interpreter or JavaScriptCore unwinds before the registered root starts the new image. A missing hook returns `ENOTSUP`. This path needs the three standard streams and a retained working directory. Extra open files without close-on-exec are unsupported.

For the arm64 Simulator, compile `tests/native-exec-simulator.m` with Foundation, the matching ios_system framework and `-Wl,-export_dynamic`. Put an empty `commandDictionary.plist` beside the executable and pass the WasmKitCommand framework binary and the guest compiled with `wasm-tools parse tests/native-exec.wat`. The test checks the interpreter through the public exact-grant API. A successful handoff prints `WasmKit native exec: PASS`. The test also checks that a guest cannot pass a read-only view of a read-write file to a native child. The worker cannot narrow the underlying descriptor by duplicating it.

For the invalid stack cases, compile `tests/interpreter-indexed-fork.wat` twice, replacing `(mut i32) (i32.const 1024)` with `(mut i64) (i64.const 1024)` and then `i32 (i32.const 1024)`. Run each module through `tests/process-control-simulator.m`. Both must return 28 (WASI EINVAL) before starting a child.

## wasm2c host imports (probe)

With WABT 1.0.42, run `node aot/wasm2c-imports.cjs GENERATED_HEADER > imports.c`. The generated definitions use the C interface in `aot/ashell-aot-host.h`; rerun the generator whenever the module changes. Only integer calls in `ashell_v1` and `wasi_snapshot_preview1`, and the non-returning Preview 1 `proc_exit`, are supported. The build must treat a nonzero generator status as failure and must not compile its output. The artifact is build-time C, not a dynamic loading path.

Run `bash tests/aot-imports.sh /absolute/path/to/wabt-1.0.42` for a hosted check of mixed integer widths, no-argument calls, exit status and unknown-module rejection. This test qualifies the C import boundary only; it does not run the Swift process bridge or an ExtensionKit child.

`aot/ashell-aot-snapshot.c` encodes the `ASA1` engine envelope and the common `ASFK v1` store. The engine adapter supplies function indices from the indexed WASM image, not native function pointers. Run `cc -std=c17 -Wall -Wextra -Werror -fsanitize=address,undefined -Iaot aot/ashell-aot-snapshot.c tests/aot-snapshot.c -o /tmp/ashell-aot-snapshot-test && /tmp/ashell-aot-snapshot-test` to check the wire bytes and rejection of invalid projections.

### Simulator host and driver checks

Point `FRAMEWORKS` at the Simulator build-product directory containing `WasmKitCommand.framework` and its matching `ios_system.framework`. With an arm64 iOS Simulator already booted, run the public host ABI probe:

```sh
xcrun --sdk iphonesimulator clang -target arm64-apple-ios26.5-simulator \
    -Iaot -F"$FRAMEWORKS" -framework WasmKitCommand -framework ios_system \
    -Wl,-rpath,"$FRAMEWORKS" -Wl,-export_dynamic tests/aot-host-simulator.m -o "$OUT/aot-host-simulator"
xcrun simctl spawn "$SIMULATOR" "$OUT/aot-host-simulator"
xcrun simctl spawn "$SIMULATOR" "$OUT/aot-host-simulator" wait-any
xcrun simctl spawn "$SIMULATOR" "$OUT/aot-host-simulator" wait-error
xcrun simctl spawn "$SIMULATOR" "$OUT/aot-host-simulator" wait-peek
# Older hosts can report stops without exporting a receipt poll hook.
xcrun --sdk iphonesimulator clang -target arm64-apple-ios26.5-simulator \
    -Iaot -F"$FRAMEWORKS" -framework WasmKitCommand -framework ios_system \
    -Wl,-rpath,"$FRAMEWORKS" -Wl,-export_dynamic -Wl,-unexported_symbol,_ashell_worker_poll_indexed_fork \
    tests/aot-host-simulator.m -o "$OUT/no-poll"
xcrun simctl spawn "$SIMULATOR" "$OUT/no-poll" wait-stop
xcrun simctl spawn "$SIMULATOR" "$OUT/aot-host-simulator" large-memory
```

`tests/aot-host-preflight.c` takes a held indexed image, a writable copy of its `ASA1` checkpoint, and the image's SHA-256 in hex. It tests acceptance, borrowed descriptor offsets, and refusal for an incorrect digest or interpreter envelope. Link it with the same frameworks and flags. The driver fixture `tests/aot-run-sjlj.c` uses the indexed status fixture generated by the a-Shell fork-profile SJLJ check, translated with WABT 1.0.42 (`wasm2c -n sjlj … -o sjlj-indexed.c`). Compile it with the generated module and import trampolines, `aot/ashell-aot-{run,snapshot}.c`, and WABT's `wasm-rt-{impl,mem-impl,exceptions-impl}.c`; run on the same Simulator and expect `aot-run-sjlj-ok`.
