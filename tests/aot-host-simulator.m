// SPDX-License-Identifier: 0BSD
#include "ashell-aot-host.h"
#include <ios_system/ios_system.h>
#include <stdio.h>
#include <unistd.h>

static uint32_t call(void *host, uint32_t memory[16], const char *module,
                     const char *name, const uint64_t *args, uint32_t count) {
    return ashell_aot_host_call(host, memory, 64, module, name, args, count);
}

int main(void) {
    const char *process = "ashell_v1", *wasi = "wasi_snapshot_preview1";
    void *host = NULL;
    char *argv[] = {"aot-host-test", "probe", NULL};
    static const char session[] = "aot-host-simulator";
    initializeEnvironment();
    ios_switchSession(session);
    ios_setStreams(stdin, stdout, stderr);
    thread_stdin = stdin;
    thread_stdout = stdout;
    thread_stderr = stderr;
    const char *envp[] = {"AOT_IDENTITY=probe", NULL};
    int error = ashell_aot_host_open(2, argv, envp, &host);
    if (error || !host) { fprintf(stderr, "AOT host open: %d\n", error); return 1; }
    uint32_t memory[16] = {0};
    int status = 0;
    if (call(host, memory, wasi, "args_sizes_get", (uint64_t[]){4, 8}, 2) ||
        memory[1] != 2 || memory[2] != 20 ||
        call(host, memory, wasi, "environ_sizes_get", (uint64_t[]){4, 8}, 2) ||
        memory[1] != 1 || memory[2] != 19) { status = 2; goto done; }
    if (call(host, memory, process, "process_identity", (uint64_t[]){16}, 1) ||
        memory[4] != getuid() || memory[5] != geteuid() ||
        memory[6] != getgid() || memory[7] != getegid()) { status = 3; goto done; }
    if (call(host, memory, process, "process_identity", (uint64_t[]){60}, 1) != (uint32_t)-21 ||
        call(host, memory, process, "process_pipe", NULL, 0) != (uint32_t)-58) { status = 4; goto done; }
    if (call(host, memory, process, "process_pipe", (uint64_t[]){16}, 1)) { status = 5; goto done; }
    uint32_t reader = memory[4], writer = memory[5];
    memory[8] = 40;
    memory[9] = 1;
    ((unsigned char *)memory)[40] = 'P';
    if (call(host, memory, wasi, "fd_write", (uint64_t[]){writer, 32, 1, 44}, 4) || memory[11] != 1 ||
        call(host, memory, wasi, "fd_close", (uint64_t[]){writer}, 1)) { status = 6; goto done; }
    ((unsigned char *)memory)[40] = 0;
    if (call(host, memory, wasi, "fd_read", (uint64_t[]){reader, 32, 1, 44}, 4) || memory[11] != 1 ||
        ((unsigned char *)memory)[40] != 'P') { status = 7; goto done; }
    if (call(host, memory, wasi, "fd_read", (uint64_t[]){reader, 32, 1, 44}, 4) || memory[11] != 0) status = 8;
done:
    ashell_aot_host_close(host);
    if (status == 0) puts("aot-host-simulator-ok");
    return status;
}
