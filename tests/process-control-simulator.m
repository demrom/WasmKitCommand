// SPDX-License-Identifier: 0BSD
#include <dlfcn.h>
#include <errno.h>
#include <ios_system/ios_system.h>
#include <stdio.h>

__attribute__((used, visibility("default")))
int ashell_host_process_control(int operation, int target, int value) {
    if (operation == 0 && target == 0 && value == 0) return 17;
    if (operation == 3 && target == 42 && value == 0) return -ESRCH;
    return -ENOTSUP;
}

// With both images loaded the worker must handle only unclaimed operations.
__attribute__((used, visibility("default")))
int ashell_worker_process_control(int operation, int target, int value) {
    if (operation == 1 && target == 0 && value == 0) return 16;
    return -EINVAL;
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    initializeEnvironment();
    ios_switchSession("process-control-simulator");
    ios_setStreams(stdin, stdout, stderr);
    thread_stdin = stdin;
    thread_stdout = stdout;
    thread_stderr = stderr;
    int (*run)(int, char **) = dlsym(RTLD_DEFAULT, "wasmkit");
    if (!run) return 3;
    char *guest[] = {"wasmkit", argv[1], NULL};
    int status = run(2, guest);
    if (status == 0) puts("interpreter-process-control-ok");
    return status;
}
