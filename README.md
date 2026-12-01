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

## wasm2c host imports (probe)

With WABT 1.0.42, run `node aot/wasm2c-imports.cjs GENERATED_HEADER > imports.c`. The generated definitions use the C interface in `aot/ashell-aot-host.h`; rerun the generator whenever the module changes. Only integer calls in `ashell_v1` and `wasi_snapshot_preview1`, and the non-returning Preview 1 `proc_exit`, are supported. The build must treat a nonzero generator status as failure and must not compile its output. The artifact is build-time C, not a dynamic loading path.

Run `bash tests/aot-imports.sh /absolute/path/to/wabt-1.0.42` for a hosted check of mixed integer widths, no-argument calls, exit status and unknown-module rejection. This test qualifies the C import boundary only; it does not run the Swift process bridge or an ExtensionKit child.

`aot/ashell-aot-snapshot.c` encodes the `ASA1` engine envelope and the common `ASFK v1` store. The engine adapter supplies function indices from the indexed WASM image, not native function pointers. Run `cc -std=c17 -Wall -Wextra -Werror -fsanitize=address,undefined -Iaot aot/ashell-aot-snapshot.c tests/aot-snapshot.c -o /tmp/ashell-aot-snapshot-test && /tmp/ashell-aot-snapshot-test` to check the wire bytes and rejection of invalid projections.
