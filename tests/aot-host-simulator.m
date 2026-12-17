// SPDX-License-Identifier: 0BSD
#include "ashell-aot-host.h"
#include <ios_system/ios_system.h>
#include <errno.h>
#include <signal.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static uint32_t call(void *host, uint32_t memory[16], const char *module,
                     const char *name, const uint64_t *args, uint32_t count) {
    return ashell_aot_host_call(host, memory, 64, module, name, args, count);
}

static int stopped, reaped, eventsUnsupported, reapError;

// Stub the app's process-domain boundary, not the host ABI under test.
__attribute__((used, visibility("default")))
int ashell_worker_process_control(int operation, int target, int value) {
    if (operation == 15 && eventsUnsupported) return -ENOTSUP;
    if (operation == 15 && target == 42) {
        if (stopped && (value & 4)) {
            if (!(value & 2)) stopped = 0;
            return (SIGSTOP << 8) | 0x7f;
        }
        return 0;
    }
    return -ESRCH;
}

static int tokens[2];
static unsigned submitted, released;

__attribute__((used, visibility("default")))
int ashell_worker_submit_indexed_fork(const char *const *argv, const char *cwd, const char *const *env,
                                     const void *slots, size_t count, int directory, int image,
                                     int checkpoint, void **handle, int *pid) {
    (void)argv; (void)cwd; (void)env; (void)slots;
    if (count != 0 || directory != -1 || image < 0 || checkpoint < 0 || submitted == 2) return EINVAL;
    *handle = &tokens[submitted];
    *pid = 41 + (int)submitted++;
    return 0;
}

__attribute__((used, visibility("default")))
int ashell_worker_poll_indexed_fork(void *handle, int *status) {
    if (handle != &tokens[1] || reaped) return -ESRCH;
    if (stopped) return 0;
    *status = 37;
    return 1;
}

__attribute__((used, visibility("default")))
int ashell_worker_reap_indexed_fork(void *handle, int *status) {
    if (handle == &tokens[0]) return reapError ? -EIO : -ESRCH;
    if (handle != &tokens[1]) return -EINVAL;
    if (reaped) return -ECHILD;
    if (stopped) return 0;
    reaped = 1;
    *status = 37 << 8;
    return 1;
}

__attribute__((used, visibility("default")))
void ashell_worker_release_indexed_fork(void *handle) {
    if (handle != &tokens[0] && handle != &tokens[1]) abort();
    ++released;
}

static int check(void *host, void *context) {
    const char *process = "ashell_v1", *wasi = "wasi_snapshot_preview1";
    uint32_t memory[16] = {0};
    uint32_t closed = call(host, memory, wasi, "fd_close", (uint64_t[]){0}, 1);
    uint32_t cwd = call(host, memory, process, "process_has_cwd", NULL, 0);
    if (closed != 8 || cwd != (context != NULL)) {
        fprintf(stderr, "exact grant: close(0)=%u, cwd=%u (expected %d)\n", closed, cwd, context != NULL);
        return 10;
    }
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
    if (call(host, memory, process, "process_control", (uint64_t[]){1, 42, 0}, 3) != (uint32_t)-71) return 12;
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

static int check_wait_any(void *host, void *context) {
    (void)context;
    const uint8_t image[8] = {0}, checkpoint[16] = {0};
    uint32_t memory[16] = {0};
    const uint64_t args[] = {UINT32_MAX, 0, 4};
    if (ashell_aot_host_submit(host, image, sizeof(image), checkpoint, sizeof(checkpoint)) != 41 ||
        ashell_aot_host_submit(host, image, sizeof(image), checkpoint, sizeof(checkpoint)) != 42) return 13;
    if (reapError && call(host, memory, "ashell_v1", "process_wait", args, 3) != (uint32_t)-29) return 27;
    uint32_t pid = call(host, memory, "ashell_v1", "process_wait", args, 3);
    if (pid != 42 || memory[1] != (37 << 8) || released != 2) return 14;
    if (call(host, memory, "ashell_v1", "process_wait", args, 3) != (uint32_t)-12) return 15;
    return 0;
}

static int check_wait_stop(void *host, void *context) {
    (void)context;
    const uint8_t image[8] = {0}, checkpoint[16] = {0};
    uint32_t memory[16] = {0};
    const uint64_t peek[] = {42, 2, 0}, consume[] = {42, 4, 4};
    if (ashell_aot_host_submit(host, image, sizeof(image), checkpoint, sizeof(checkpoint)) != 41 ||
        ashell_aot_host_submit(host, image, sizeof(image), checkpoint, sizeof(checkpoint)) != 42) return 18;
    stopped = 1;
    if (call(host, memory, "ashell_v1", "process_wait", peek, 3) != 42) return 19;
    if (call(host, memory, "ashell_v1", "process_wait", consume, 3) != 42 ||
        memory[1] != ((SIGSTOP << 8) | 0x7f)) return 20;
    return 0;
}

static int check_wait_peek(void *host, void *context) {
    int result = check_wait_stop(host, context);
    if (result) return result;
    uint32_t memory[16] = {0};
    const uint64_t peek[] = {42, 2, 0}, consume[] = {42, 4, 4};
    // A worker without job control can still report an exit.
    eventsUnsupported = 1;
    // A readiness check must leave the exit available in the broker.
    if (call(host, memory, "ashell_v1", "process_wait", peek, 3) != 42) return 21;
    int status = 0;
    if (ashell_worker_poll_indexed_fork(&tokens[1], &status) != 1 || status != 37) return 22;
    if (call(host, memory, "ashell_v1", "process_wait", consume, 3) != 42 ||
        memory[1] != (37 << 8)) return 23;
    if (call(host, memory, "ashell_v1", "process_wait", peek, 3) != (uint32_t)-12) return 24;
    const uint64_t stale[] = {41, 2, 0};
    if (call(host, memory, "ashell_v1", "process_wait", stale, 3) != (uint32_t)-12) return 26;
    const uint64_t any[] = {UINT32_MAX, 3, 0};
    if (call(host, memory, "ashell_v1", "process_wait", any, 3) != (uint32_t)-12) return 25;
    return 0;
}

static int check_large_memory(void *host, void *context) {
    (void)context;
    size_t size = 33 * 1024 * 1024;
    uint32_t *memory = calloc(1, size);
    if (!memory) return 16;
    uint32_t error = ashell_aot_host_call(host, memory, size, "wasi_snapshot_preview1", "args_sizes_get",
                                         (uint64_t[]){4, 8}, 2);
    int status = error || memory[1] != 2 ? 17 : 0;
    free(memory);
    return status;
}

int main(int argc, char **check_argv) {
    char *argv[] = {"aot-host-test", "probe", NULL};
    const char *env[] = {"AOT_IDENTITY=probe", NULL};
    initializeEnvironment();
    ios_switchSession("aot-host-simulator");
    ios_setStreams(stdin, stdout, stderr);
    thread_stdin = stdin;
    thread_stdout = stdout;
    thread_stderr = stderr;
    if (argc == 2 && !strcmp(check_argv[1], "wait-stop"))
        return ashell_aot_host_run(2, argv, env, NULL, NULL, NULL, 0, -1, NULL, check_wait_stop);
    if (argc == 2 && !strcmp(check_argv[1], "wait-peek"))
        return ashell_aot_host_run(2, argv, env, NULL, NULL, NULL, 0, -1, NULL, check_wait_peek);
    reapError = argc == 2 && !strcmp(check_argv[1], "wait-error");
    if (reapError || (argc == 2 && !strcmp(check_argv[1], "wait-any")))
        return ashell_aot_host_run(2, argv, env, NULL, NULL, NULL, 0, -1, NULL, check_wait_any);
    if (argc == 2 && !strcmp(check_argv[1], "large-memory"))
        return ashell_aot_host_run(2, argv, env, NULL, NULL, NULL, 0, -1, NULL, check_large_memory);
    int status = ashell_aot_host_run(2, argv, env, NULL, NULL, NULL, 0, -1, NULL, check);
    if (status) return status;
    int directory = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (directory < 0) return 11;
    status = ashell_aot_host_run(2, argv, env, NULL, NULL, NULL, 0, directory, &directory, check);
    close(directory);
    if (!status) puts("aot-host-simulator-ok");
    return status;
}
