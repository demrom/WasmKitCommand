// SPDX-License-Identifier: 0BSD
#include "ashell-aot-host.h"
#include <ios_system/ios_system.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int check_aot(void *host, void *context) {
    (void)context;
    char memory[] = "outer\0inner\0..\0leaf";
    const uint32_t offsets[] = {0, 6, 12, 15, sizeof(memory) - 1};
    const uint32_t lengths[] = {5, 5, 2, 4, 2};
    const int32_t expected[] = {0, 0, -63, 0, -21};
    if (ashell_aot_host_call(host, memory, sizeof(memory), "ashell_v1", "process_has_cwd", NULL, 0) != 0)
        return 45;
    for (uint32_t i = 0; i < sizeof(expected) / sizeof(expected[0]); ++i) {
        uint64_t args[] = {i ? INT32_MAX : 50, offsets[i], lengths[i]};
        int32_t result = (int32_t)ashell_aot_host_call(
            host, memory, sizeof(memory), "ashell_v1", "process_chdir_at", args, 3);
        if (result != expected[i]) {
            fprintf(stderr, "cwd AOT row %u: got %d, expected %d\n", i, result, expected[i]);
            return 40 + (int)i;
        }
    }
    return ashell_aot_host_call(host, memory, sizeof(memory), "ashell_v1", "process_has_cwd", NULL, 0) == 1 ? 0 : 46;
}

int main(int argc, char **argv) {
    if (argc != 4) return 2;
    initializeEnvironment();
    ios_switchSession("process-cwd-simulator");
    ios_setStreams(stdin, stdout, stderr);
    thread_stdin = stdin;
    thread_stdout = stdout;
    thread_stderr = stderr;
    int directory = open(argv[3], O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (directory < 0) return 3;
    char *guest_argv[] = {"wasmkit", argv[2], NULL};
    const int records[] = {directory, 50, 0x100};
    const char *labels[] = {"."};
    int status;
    if (!strcmp(argv[1], "aot")) {
        const char *env[] = {NULL};
        status = ashell_aot_host_run(2, guest_argv, env, NULL, records, labels, 1, -1, NULL, check_aot);
    } else {
        typedef int (*run_exact)(int, char **, int, const int *, const char *const *, ptrdiff_t, int);
        run_exact run = (run_exact)dlsym(RTLD_DEFAULT, "wasmkit_with_exact_process_grant");
        int image = open(argv[2], O_RDONLY | O_CLOEXEC);
        if (!run || image < 0) return 4;
        status = run(2, guest_argv, image, records, labels, 1, -1);
        close(image);
    }
    close(directory);
    if (!status) printf("cwd-%s-ok\n", argv[1]);
    return status;
}
