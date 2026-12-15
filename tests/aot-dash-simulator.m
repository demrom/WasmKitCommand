// SPDX-License-Identifier: 0BSD
// A command-host smoke test, not an ExtensionKit admission test.
#include <ios_system/ios_system.h>
#include <stdio.h>

int ashell_wasm_aot(int argc, char **argv);

int main(void) {
    static const char session[] = "aot-dash-simulator";
    initializeEnvironment();
    ios_switchSession(session);
    ios_setStreams(stdin, stdout, stderr);
    thread_stdin = stdin;
    thread_stdout = stdout;
    thread_stderr = stderr;
    char *args[] = {"wasm-aot", "-c", "printf 'aot-dash-simulator-ok\\n'; exit 37", NULL};
    if (ashell_wasm_aot(3, args) != 37) return 1;
    args[2] = "i=0; while [ \"$i\" -lt 200 ]; do i=$((i + 1)); done; [ \"$i\" = 200 ]";
    return ashell_wasm_aot(3, args);
}
