// SPDX-License-Identifier: 0BSD
#include "ashell-aot-host.h"
#include <errno.h>
#include <fcntl.h>
#include <ios_system/ios_system.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static unsigned calls;

// Replace only the outer lease broker. The wrapper and WASI are real.
__attribute__((used, visibility("default")))
int herdr_worker_open_null_device(int access, int *opened) {
    ++calls;
    if (access != O_WRONLY) return EINVAL;
    *opened = open("/dev/null", O_WRONLY | O_NOFOLLOW | O_CLOEXEC);
    return *opened < 0 ? errno : 0;
}

static int check_null(void *host, void *context) {
    (void)context;
    static const char wasi[] = "wasi_snapshot_preview1";
    char memory[64] = "dev/null\0dev/zero";
    uint64_t open_args[] = {3, 0, 0, 8, 9, 64, 0, 0, 32};
    for (unsigned i = 0; i < 2; ++i) {
        if (i) { open_args[4] = 1; open_args[7] = 1; }
        uint32_t status = ashell_aot_host_call(host, memory, sizeof(memory), wasi, "path_open", open_args, 9);
        if (status || calls != i + 1) {
            fprintf(stderr, "shell null row %u: errno=%u broker_calls=%u\n", i, status, calls);
            return 40 + (int)i;
        }
        uint32_t guest_fd;
        memcpy(&guest_fd, memory + 32, sizeof(guest_fd));
        const uint64_t close_args[] = {guest_fd};
        if (ashell_aot_host_call(host, memory, sizeof(memory), wasi, "fd_close", close_args, 1)) return 42;
    }
    // Exact null path and ordinary write options only; nothing else reaches the broker.
    open_args[4] = 5;
    open_args[7] = 0;
    if (!ashell_aot_host_call(host, memory, sizeof(memory), wasi, "path_open", open_args, 9) || calls != 2) return 43;
    open_args[2] = 9;
    open_args[4] = 0;
    if (!ashell_aot_host_call(host, memory, sizeof(memory), wasi, "path_open", open_args, 9) || calls != 2) return 44;
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    initializeEnvironment();
    ios_switchSession("process-null-flags");
    ios_setStreams(stdin, stdout, stderr);
    thread_stdin = stdin;
    thread_stdout = stdout;
    thread_stderr = stderr;
    int dir = open(argv[1], O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dir < 0) return 3;
    char *args[] = {"process-null-flags", NULL};
    const char *labels[] = {"/"};
    const char *env[] = {NULL};
    const int records[] = {dir, 3, 0x100};
    int status = ashell_aot_host_run(1, args, env, NULL, records, labels, 1, -1, NULL, check_null);
    close(dir);
    if (!status) puts("process-null-flags-ok");
    return status;
}
