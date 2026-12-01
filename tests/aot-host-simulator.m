// SPDX-License-Identifier: 0BSD
#include "ashell-aot-host.h"
#include <ios_system/ios_system.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static uint32_t call(void *host, uint32_t memory[16], const char *module,
                     const char *name, const uint64_t *args, uint32_t count) {
    return ashell_aot_host_call(host, memory, 64, module, name, args, count);
}

static int check(void *host, void *context) {
    (void)context;
    const char *process = "ashell_v1", *wasi = "wasi_snapshot_preview1";
    uint32_t memory[16] = {0};
    if (call(host, memory, wasi, "args_sizes_get", (uint64_t[]){4, 8}, 2) ||
        memory[1] != 2 || memory[2] != 20 ||
        call(host, memory, wasi, "environ_sizes_get", (uint64_t[]){4, 8}, 2) ||
        memory[1] != 1 || memory[2] < sizeof("AOT_IDENTITY=probe") ||
        call(host, memory, wasi, "environ_get", (uint64_t[]){4, 16}, 2) || memory[1] != 16 ||
        strcmp((char *)memory + 16, "AOT_IDENTITY=probe")) return 2;
    if (call(host, memory, process, "process_identity", (uint64_t[]){16}, 1) ||
        memory[4] != getuid() || memory[5] != geteuid() ||
        memory[6] != getgid() || memory[7] != getegid()) return 3;
    if (call(host, memory, process, "process_identity", (uint64_t[]){60}, 1) != (uint32_t)-21 ||
        call(host, memory, process, "process_pipe", NULL, 0) != (uint32_t)-58 ||
        call(host, memory, wasi, "args_sizes_get", (uint64_t[]){63, 8}, 2) != 21) return 4;
    if (call(host, memory, process, "process_pipe", (uint64_t[]){16}, 1)) return 5;
    uint32_t reader = memory[4], writer = memory[5];
    uint32_t copy = call(host, memory, process, "process_dup", (uint64_t[]){writer, 60}, 2);
    if (copy != 60 || call(host, memory, process, "process_fd_flags", (uint64_t[]){copy, 1}, 2) ||
        call(host, memory, process, "process_dup2", (uint64_t[]){copy, copy}, 2) ||
        call(host, memory, process, "process_fd_flags", (uint64_t[]){copy, UINT32_MAX}, 2) != 1 ||
        call(host, memory, process, "process_dup2", (uint64_t[]){writer, copy}, 2) ||
        call(host, memory, process, "process_fd_flags", (uint64_t[]){copy, UINT32_MAX}, 2)) return 6;
    memory[8] = 40;
    memory[9] = 1;
    ((unsigned char *)memory)[40] = 'P';
    if (call(host, memory, wasi, "fd_close", (uint64_t[]){writer}, 1) ||
        call(host, memory, wasi, "fd_write", (uint64_t[]){copy, 32, 1, 44}, 4) || memory[11] != 1 ||
        call(host, memory, wasi, "fd_close", (uint64_t[]){copy}, 1)) return 7;
    ((unsigned char *)memory)[40] = 0;
    if (call(host, memory, wasi, "fd_read", (uint64_t[]){reader, 32, 1, 44}, 4) || memory[11] != 1 ||
        ((unsigned char *)memory)[40] != 'P') return 8;
    if (call(host, memory, wasi, "fd_read", (uint64_t[]){reader, 32, 1, 44}, 4) || memory[11] != 0) return 9;
    return 0;
}

int main(void) {
    char *argv[] = {"aot-host-test", "probe", NULL};
    const char *env[] = {"AOT_IDENTITY=probe", NULL};
    initializeEnvironment();
    ios_switchSession("aot-host-simulator");
    ios_setStreams(stdin, stdout, stderr);
    thread_stdin = stdin;
    thread_stdout = stdout;
    thread_stderr = stderr;
    int status = ashell_aot_host_run(2, argv, env, NULL, NULL, NULL, 0, -1, NULL, check);
    if (!status) puts("aot-host-simulator-ok");
    return status;
}
