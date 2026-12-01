// SPDX-License-Identifier: 0BSD
#import <Foundation/Foundation.h>
#import <ios_system/ios_system.h>
#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>

int ashell_aot_dash(int argc, char **argv, const char *const *envp, void *state,
                    const int *records, const char *const *labels, size_t count, int cwd);

static int run_with_environment(int argc, char **argv, void *state, const int *records,
                                const char *const *labels, size_t count, int cwd) {
    @autoreleasepool {
        NSArray<NSString *> *environment = environmentAsArray();
        if (environment.count > 256) {
            if (thread_stderr) fputs("wasm-aot: environment exceeds 256 entries\n", thread_stderr);
            return 126;
        }
        const char **entries = calloc(environment.count + 1, sizeof(*entries));
        if (!entries) return 126;
        for (NSUInteger i = 0; i < environment.count; ++i) entries[i] = environment[i].UTF8String;
        int status = ashell_aot_dash(argc, argv, entries, state, records, labels, count, cwd);
        free(entries);
        return status;
    }
}

__attribute__((visibility("default")))
int ashell_wasm_aot(int argc, char **argv) {
    if (!thread_stdin || !thread_stdout || !thread_stderr) return 126;
    // The optional root gets the explicit command streams and held working
    // directory, never the interpreter's legacy unrestricted root preopen.
    int records[] = {fileno(thread_stdin), 0, 0, fileno(thread_stdout), 1, 0, fileno(thread_stderr), 2, 0};
    const char *labels[] = {NULL, NULL, NULL};
    int cwd = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (cwd < 0) return 126;
    int result = run_with_environment(argc, argv, NULL, records, labels, 3, cwd);
    close(cwd);
    return result;
}

__attribute__((visibility("default")))
int wasm_aot_with_indexed_process_grant(int argc, char **argv, void *state, const int *records,
                                       const char *const *labels, size_t count, int cwd) {
    if (!state) return 126;
    return run_with_environment(argc, argv, state, records, labels, count, cwd);
}
