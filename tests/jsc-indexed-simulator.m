// SPDX-License-Identifier: 0BSD
#include <ios_system/ios_system.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 5) return 2;
    initializeEnvironment();
    ios_switchSession("jsc-indexed-simulator");
    ios_setStreams(stdin, stdout, stderr);
    thread_stdin = stdin;
    thread_stdout = stdout;
    thread_stderr = stderr;
    typedef int (*prepare_fn)(int, int, void **);
    typedef int (*resume_fn)(int, char **, void *, const int *, const char *const *, ptrdiff_t, int);
    typedef void (*release_fn)(void *);
    prepare_fn prepare = (prepare_fn)dlsym(RTLD_DEFAULT, "ashell_wasm_jsc_prepare_indexed_fork");
    resume_fn resume = (resume_fn)dlsym(RTLD_DEFAULT, "wasm_jsc_with_indexed_process_grant");
    release_fn release = (release_fn)dlsym(RTLD_DEFAULT, "ashell_wasm_jsc_release_indexed_fork");
    if (!prepare || !resume || !release) {
        puts("missing ASJ1 entry");
        return 40;
    }
    int image = open(argv[2], O_RDONLY | O_CLOEXEC);
    int frame = open(argv[3], O_RDONLY | O_CLOEXEC);
    int directory = open(argv[4], O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (image < 0 || frame < 0 || directory < 0) return 3;
    void *state = NULL;
    int result = prepare(image, frame, &state);
    close(image);
    close(frame);
    if (!strcmp(argv[1], "reject")) {
        if (state) release(state);
        if (result != ENOEXEC || state) return 41;
        puts("ASJ1 invalid checkpoint rejected");
        return 0;
    }
    if (result != 0 || !state) {
        fprintf(stderr, "ASJ1 prepare: %d\n", result);
        return 42;
    }
    char *guest_argv[] = {"wasm-jsc", argv[2], NULL};
    const int records[] = {directory, 3, 0x100};
    const char *labels[] = {"."};
    result = resume(2, guest_argv, state, records, labels, 1, directory);
    release(state);
    close(directory);
    if (result != 47) {
        fprintf(stderr, "ASJ1 resume: %d, expected 47\n", result);
        return 43;
    }
    puts("ASJ1 child resumed with fork result 0 and restored memory");
    return 0;
}
