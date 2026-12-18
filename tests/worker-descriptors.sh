#!/usr/bin/env bash
set -euo pipefail

# Usage: bash tests/worker-descriptors.sh EMPTY_OUTPUT_DIRECTORY
# WASMKIT_COMMAND_SWIFT can select the upstream command while keeping the guest
# and fixture worker identical.
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
root=$(dirname "$here")
out=${1:?output directory required}
mkdir -p "$out"
out=$(CDPATH='' cd -- "$out" && pwd)
test ! -e "$out/host" || { printf 'Use a fresh output directory\n' >&2; exit 2; }

shim="$here/command-host/Sources/ios_system"
mkdir -p "$out/host/Sources/WasmKitCommand"
cp "$here/command-host/Package.swift" "$here/command-host/Package.resolved" "$out/host/"
cp -R "$here/command-host/Sources/Runner" "$out/host/Sources/"
cp "${WASMKIT_COMMAND_SWIFT:-$root/WasmKitCommand.swift}" "$out/host/Sources/WasmKitCommand/WasmKitCommand.swift"
xcrun clang -mmacosx-version-min=15.0 -c -fobjc-arc "$shim/streams.m" -I "$shim/include" -o "$out/streams.o"
xcrun clang -mmacosx-version-min=15.0 -Wall -Wextra -Werror -c "$here/worker-descriptors.c" -o "$out/worker.o"
wasm-tools parse "$here/worker-descriptors.wat" -o "$out/guest.wasm"
WASMKIT_SOURCE="${WASMKIT_SOURCE:-$root/WasmKit}" swift build --build-system native \
    --package-path "$out/host" --scratch-path "$out/host-build" -j 2 \
    --force-resolved-versions \
    -Xswiftc -I -Xswiftc "$shim/include" -Xlinker "$out/streams.o" -Xlinker "$out/worker.o"
# Ordinary command with no inherited descriptors must still run.
printf '%s\n' '(module (memory (export "memory") 1) (func (export "_start")))' >"$out/control.wat"
wasm-tools parse "$out/control.wat" -o "$out/control.wasm"
"$out/host-build/debug/Runner" "$out/control.wasm"
wasm-tools parse "$here/process-empty-env.wat" -o "$out/empty-env.wasm"
env -i K= "$out/host-build/debug/Runner" "$out/empty-env.wasm"
mkdir "$out/grant" "$out/grant/cwd" "$out/grant/replacement"
printf 'AB' >"$out/grant/input"
printf 'C' >"$out/grant/cwd/marker"
printf 'X' >"$out/grant/replacement/marker"
(
    cd "$out/grant"
    TEST_WORKER_GRANT=1 "$out/host-build/debug/Runner" "$out/guest.wasm"
)
# A streams-only grant without preopens must not use legacy path fallbacks.
wasm-tools parse "$here/worker-streams-only.wat" -o "$out/streams-only.wasm"
(
    cd "$out/grant"
    TEST_WORKER_GRANT=streams "$out/host-build/debug/Runner" "$out/streams-only.wasm" < /dev/null
    test ! -e ambient
)
# Exact export must use the borrowed image and capability table, not argv or TLS.
run_explicit() {
    local fixture="$out/$1" guest=$2
    mkdir -p "$fixture/cwd" "$fixture/replacement"
    printf 'AB' >"$fixture/input"
    printf 'C' >"$fixture/cwd/marker"
    printf 'X' >"$fixture/replacement/marker"
    if [[ $1 == spawn || $1 == spawn-open-errors ]]; then
        printf ABAB >"$fixture/input"
        wasm-tools parse "$here/process-spawn-child.wat" -o "$fixture/cwd/child.wasm"
        chmod 700 "$fixture/cwd/child.wasm"
    fi
    if [[ $1 == permissions ]]; then
        printf 'W' >"$fixture/cwd/writable"
        printf 'S' >"$fixture/cwd/sentry"
    fi
    (
        cd "$fixture"
        TEST_EXPLICIT_WORKER_GRANT=1 "$out/host-build/debug/Runner" "$guest"
    )
}
run_explicit explicit "$out/guest.wasm"
wasm-tools parse "$here/worker-exact-imports.wat" -o "$out/exact-imports.wasm"
run_explicit explicit-imports "$out/exact-imports.wasm"
# Run on kernels that support resolving a path beneath a retained descriptor.
if [[ $(sw_vers -productVersion | cut -d. -f1) -ge 26 ]]; then
    wasm-tools parse "$here/nested-fork.wat" -o "$out/nested.wasm"
    mkdir -p "$out/nested/cwd"
    (cd "$out/nested" && "$out/host-build/debug/Runner" "$out/nested.wasm")
    wasm-tools parse "$here/process-root.wat" -o "$out/root.wasm"
    mkdir -p "$out/scene/cwd/sub"
    printf C > "$out/scene/cwd/marker"
    (cd "$out/scene" && "$out/host-build/debug/Runner" "$out/root.wasm")
    wasm-tools parse "$here/process-stat.wat" -o "$out/stat.wasm"
    # The guest applies 027. A stricter native mask must keep its restrictions.
    check_creation() {
        local mask=$1 fixture="$out/creation-$1"
        mkdir -p "$fixture/cwd"
        (umask "$mask"; cd "$fixture" && "$out/host-build/debug/Runner" "$out/stat.wasm")
        test "$(stat -f %Lp "$fixture/cwd/dir")" = "$2"
        test "$(stat -f %Lp "$fixture/cwd/dir/key")" = "$3"
    }
    check_creation 022 750 640
    check_creation 077 700 600
    mkdir -p "$out/reset/cwd"
    wasm-tools parse "$here/process-exec-reset.wat" -o "$out/reset.wasm"
    wasm-tools parse "$here/process-exec-next.wat" -o "$out/reset/cwd/next.wasm"
    chmod 700 "$out/reset/cwd/next.wasm"
    run_explicit reset "$out/reset.wasm"
    mkdir -p "$out/legacy/cwd"
    wasm-tools parse "$here/process-exec-legacy.wat" -o "$out/legacy.wasm"
    cp "$out/control.wasm" "$out/legacy/cwd/next.wasm"
    chmod 700 "$out/legacy/cwd/next.wasm"
    TEST_LEGACY_WORKER=1 run_explicit legacy "$out/legacy.wasm"
    wasm-tools parse "$here/process-spawn.wat" -o "$out/spawn.wasm"
    K=parent run_explicit spawn "$out/spawn.wasm"
    wasm-tools parse "$here/spawn-open-errors.wat" -o "$out/spawn-open-errors.wasm"
    TEST_ABSOLUTE_GRANT=1 run_explicit spawn-open-errors "$out/spawn-open-errors.wasm"
    test -f "$out/spawn-open-errors/moved/created"
    test ! -e "$out/spawn-open-errors/cwd/created"
    wasm-tools parse "$here/process-permissions.wat" -o "$out/permissions.wasm"
    (umask 022; run_explicit permissions "$out/permissions.wasm")
    test "$(stat -f %Lp "$out/permissions/moved/marker")" = 600
    test "$(stat -f %Lp "$out/permissions/cwd/marker")" = 644
    test "$(stat -f %Lp "$out/permissions/moved/writable")" = 600
    test "$(stat -f %Lp "$out/permissions/moved/sentry")" = 644
    test "$(stat -f %Lp "$out/permissions/input")" = 644
fi
