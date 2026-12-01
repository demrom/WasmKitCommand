#!/usr/bin/env bash
set -euo pipefail
# Usage: bash tests/aot-imports.sh /absolute/path/to/wabt-1.0.42
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
wabt=${1:?WABT 1.0.42 directory required}
work=$(mktemp -d "${TMPDIR:-/tmp}/ashell-aot-imports.XXXXXXXX")
printf 'AOT import receipts: %s\n' "$work"
rt=$wabt/share/wabt/wasm2c
"$wabt/bin/wat2wasm" "$root/tests/aot-imports.wat" -o "$work/image.wasm"
"$wabt/bin/wasm2c" -n importtest "$work/image.wasm" -o "$work/aot-imports-image.c"
node "$root/aot/wasm2c-imports.cjs" "$work/aot-imports-image.h" > "$work/imports.c"
cc -Oz -I"$work" -I"$root/aot" -I"$wabt/include" -I"$rt" \
    "$root/tests/aot-imports.c" "$work/imports.c" "$work/aot-imports-image.c" \
    "$rt/wasm-rt-impl.c" "$rt/wasm-rt-mem-impl.c" -o "$work/runner"
status=0
"$work/runner" > "$work/actual" || status=$?
test "$status" -eq 37
printf 'aot-import-bits-ok\n' > "$work/expected"
diff -u "$work/expected" "$work/actual"
printf '(module (import "unknown" "host" (func)))\n' > "$work/unknown.wat"
"$wabt/bin/wat2wasm" "$work/unknown.wat" -o "$work/unknown.wasm"
"$wabt/bin/wasm2c" "$work/unknown.wasm" -o "$work/unknown.c"
if node "$root/aot/wasm2c-imports.cjs" "$work/unknown.h" > "$work/invalid.c" 2> "$work/invalid.err"; then exit 1; fi
test ! -s "$work/invalid.c"
grep -F 'unsupported import' "$work/invalid.err"
printf 'aot-import-trampolines-ok\n'
