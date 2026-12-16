// SPDX-License-Identifier: 0BSD
#import <ios_system/ios_system.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static int image, output[2], directory, calls, resumed;
static pid_t root;
static int (*run)(int, char **, int, const int *, const char *const *, ptrdiff_t, int);
static int (*stage)(const char *, char *const [], char *const [], const int *, int);

// The external stock launcher has no installed image in this fixture.
int ashell_wasi_spawn_stock(const char *path, int cwd, const char *const *argv,
                            const char *const *envp, const int *streams, void **receipt, int *pid) {
    (void)path; (void)cwd; (void)argv; (void)envp; (void)streams; (void)receipt; (void)pid;
    return ENOENT;
}
int ashell_wasi_reap_stock(void *receipt, int *status) { (void)receipt; (void)status; return ECHILD; }
int ashell_wasi_signal_stock(void *receipt, int sig) { (void)receipt; (void)sig; return ESRCH; }
void ashell_wasi_release_stock(void *receipt) { (void)receipt; }

// This worker exports one registered image to the guest.
int ashell_worker_stage_native_exec(const char *name, char *const argv[], char *const envp[],
                                    const int streams[3], int cwd) {
    if (strcmp(name, "exec-target")) return ENOENT;
    return stage(name, argv, envp, streams, cwd);
}

int exec_target(int argc, char **argv) {
    calls++;
    if (ios_currentPid() != root || !resumed || argc != 3 || argv[argc]) return 41;
    if (strcmp(argv[0], "alias") || *argv[1] || strcmp(argv[2], "two words; $HOME")) return 42;
    if (!ios_getenv("REPLACEMENT") || strcmp(ios_getenv("REPLACEMENT"), "after")) return 43;
    fputs("replaced", thread_stdout);
    return 17;
}

int exec_source(int argc, char **argv) {
    // The guest may only read this descriptor even though the host can write it.
    int input = open("/dev/null", O_RDWR);
    if (input < 0) return 40;
    int records[] = {STDIN_FILENO, 0, 0, output[1], 1, 0, STDERR_FILENO, 2, 0,
                     input, 3, 0x600 | FD_CLOEXEC};
    const char *labels[] = {NULL, NULL, NULL, NULL};
    int status = run(argc, argv, image, records, labels, 4, directory);
    close(input);
    if (status == 0) resumed = 1;
    return status;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 3) return 2;
        void *framework = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
        if (!framework) { fprintf(stderr, "%s\n", dlerror()); return 3; }
        run = dlsym(framework, "wasmkit_with_exact_process_grant");
        stage = dlsym(RTLD_DEFAULT, "ios_stage_registered_worker_exec");
        if (!run || !stage) return 4;
        replaceCommand(@"exec-source", @"exec_source", false);
        replaceCommand(@"exec-target", @"exec_target", false);
        initializeEnvironment();
        ios_switchSession("native-exec");
        ios_setStreams(stdin, stdout, stderr);
        thread_stdin = stdin;
        thread_stdout = stdout;
        thread_stderr = stderr;
        joinMainThread = false;
        directory = open(".", O_RDONLY | O_DIRECTORY);
        image = open(argv[2], O_RDONLY);
        if (image < 0 || directory < 0 || pipe(output)) return 5;
        char *const guest[] = {"wasmkit", "guest.wasm", NULL};
        root = ios_fork();
        if (root < 0 || ios_start_registered_worker_root("exec-source", guest)) return 6;
        int status = -1;
        if (ios_full_waitpid(root, &status, 0) != root || !WIFEXITED(status) || WEXITSTATUS(status) != 17 || calls != 1) {
            fprintf(stderr, "exit=%d calls=%d\n", WEXITSTATUS(status), calls);
            return 7;
        }
        close(output[1]);
        if (fcntl(output[0], F_SETFL, O_NONBLOCK)) return 8;
        char data[10] = {0};
        if (read(output[0], data, sizeof(data)) != 8 || strcmp(data, "replaced") || read(output[0], data, 1) != 0) return 9;
        close(output[0]);
        close(image);
        close(directory);
        puts("WasmKit native exec: PASS");
    }
    return 0;
}
