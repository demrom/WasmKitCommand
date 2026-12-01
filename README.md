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

## Inherited descriptors

A host can transfer open descriptors to the normal `wasmkit` entry point. The optional `herdr_worker_take_process_capabilities` hook returns an array of three-int records (native FD, guest slot, flags) and a malloc-owned trailer describing directory slots and their guest labels. The command frees any returned trailer, even on error, and takes ownership of descriptor records only on success. Without the capability hook or a worker grant, ordinary commands keep their existing stdio and preopens.

The trailer uses little-endian signed 32-bit fields. The optional first pair `(-1, -2)` marks a complete table; omitted slots stay closed. The pair `(-1, -1)` keeps the standard streams but suppresses default preopens. Each remaining record contains a directory slot and either `-1` (not a preopen) or the byte count of a NUL-terminated UTF-8 guest label. Directory slots below 3 are allowed only in complete tables. Labels are not reopened as native paths. With a complete table, both terminal imports return `-59` (`ENOTTY`) without accessing the host's default streams.

On macOS, use Swift 6.3 or newer and `wasm-tools` to check the normal command with the command-host shim:

```sh
bash tests/worker-descriptors.sh "$(mktemp -d)"
```

## wasm2c host imports (probe)

With WABT 1.0.42, run `node aot/wasm2c-imports.cjs GENERATED_HEADER > imports.c`. The generated definitions use the C interface in `aot/ashell-aot-host.h`; rerun the generator whenever the module changes. Only integer calls in `ashell_v1` and `wasi_snapshot_preview1`, and the non-returning Preview 1 `proc_exit`, are supported. The build must treat a nonzero generator status as failure and must not compile its output. The artifact is build-time C, not a dynamic loading path.

Run `bash tests/aot-imports.sh /absolute/path/to/wabt-1.0.42` for a hosted check of mixed integer widths, no-argument calls, exit status and unknown-module rejection. This test qualifies the C import boundary only; it does not run the Swift process bridge or an ExtensionKit child.

`aot/ashell-aot-snapshot.c` encodes the `ASA1` engine envelope and the common `ASFK v1` store. The engine adapter supplies function indices from the indexed WASM image, not native function pointers. Run `cc -std=c17 -Wall -Wextra -Werror -fsanitize=address,undefined -Iaot aot/ashell-aot-snapshot.c tests/aot-snapshot.c -o /tmp/ashell-aot-snapshot-test && /tmp/ashell-aot-snapshot-test` to check the wire bytes and rejection of invalid projections.
