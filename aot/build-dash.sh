#!/bin/bash
# SPDX-License-Identifier: 0BSD
# Build a static archive to force-load into the signed WasmKitCommand framework.
set -euo pipefail
if [ "$#" -ne 6 ]; then
    echo 'usage: build-dash.sh iphonesimulator|iphoneos TARGET_VERSION WABT_DIR IMAGE.wasm FRAMEWORK_DIR OUTPUT_DIR' >&2
    exit 2
fi
sdk=$1 version=$2 wabt=$3 image=$4 frameworks=$5 out=$6
case $sdk in
    iphonesimulator) target=arm64-apple-ios${version}-simulator ;;
    iphoneos) target=arm64-apple-ios${version} ;;
    *) exit 2 ;;
esac
src=$(cd -- "$(dirname -- "$0")" && pwd)
rt=$wabt/share/wabt/wasm2c
mkdir -p "$out"
"$wabt/bin/wasm2c" -n ashelldash "$image" -o "$out/dash.c"
node "$src/wasm2c-imports.cjs" "$out/dash.h" > "$out/dash-imports.c"
node "$src/wasm2c-image.cjs" "$wabt/bin" "$image" ashelldash > "$out/image.h"
{
    printf 'static const uint8_t ashelldash_wasm[] = {\n'
    xxd -i < "$image"
    printf '};\n'
} > "$out/image-bytes.h"
objects=()
for input in "$out/dash.c" "$out/dash-imports.c" "$src/ashell-aot-dash.c" "$src/ashell-aot-command.m" \
    "$src/ashell-aot-run.c" "$src/ashell-aot-snapshot.c" "$rt/wasm-rt-impl.c" "$rt/wasm-rt-mem-impl.c" "$rt/wasm-rt-exceptions-impl.c"; do
    name=$(basename "${input%.*}")
    object=$out/$name.o
    xcrun --sdk "$sdk" clang -target "$target" -O2 -fvisibility=hidden -DWASM_RT_MEMCHECK_BOUNDS_CHECK=1 -DWASM_RT_STACK_DEPTH_COUNT=1 -DWASM_RT_STACK_EXHAUSTION_HANDLER=0 \
        -I "$wabt/include" -I "$rt" -I "$src" -I "$out" -F "$frameworks" -c "$input" -o "$object"
    objects+=("$object")
done
xcrun --sdk "$sdk" libtool -static -D -o "$out/libashell-aot-dash.a" "${objects[@]}"
