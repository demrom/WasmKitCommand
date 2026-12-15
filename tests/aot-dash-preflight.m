// SPDX-License-Identifier: 0BSD
// Replace only the app's worker allocation. The Swift sender, descriptor
// snapshot, native unwind and digest-bound preflight run unchanged.
#include "ashell-aot-host.h"
#include <ios_system/ios_system.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

int ashell_wasm_aot(int argc, char **argv);
int ashell_wasm_aot_prepare_indexed_fork(int image, int checkpoint, void **continuation);
void ashell_wasm_aot_release_indexed_fork(void *continuation);

struct grant_slot { int fd, slot, flags; const char *label; };
static int submissions, token;
static const char *output;

static int copy_checkpoint(int source, const char *path) {
    int destination = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (destination < 0) return errno;
    unsigned char buffer[16384];
    int error = 0;
    off_t offset = 0;
    for (;;) {
        ssize_t count = pread(source, buffer, sizeof(buffer), offset);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { if (count < 0) error = errno; break; }
        for (ssize_t sent = 0; sent < count;) {
            ssize_t written = write(destination, buffer + sent, (size_t)(count - sent));
            if (written < 0 && errno == EINTR) continue;
            if (written <= 0) { error = written < 0 ? errno : EIO; break; }
            sent += written;
        }
        if (error) break;
        offset += count;
    }
    if (close(destination) && !error) error = errno;
    return error;
}

__attribute__((used, visibility("default")))
int ashell_worker_submit_indexed_fork(const char *const *args, const char *cwd, const char *const *env,
                                      const struct grant_slot *slots, size_t count, int directory,
                                      int image, int checkpoint, void **handle, int *pid) {
    ++submissions;
    if (!args || !args[0] || !cwd || cwd[0] != '/' || !env || directory < 0 || count != 3) return EPROTO;
    struct stat held, named;
    if (fstat(directory, &held) || stat(cwd, &named) || held.st_dev != named.st_dev || held.st_ino != named.st_ino)
        return EPROTO;
    for (int i = 0; i < 3; ++i) {
        // Exact Swift snapshots carry explicit access, distinct from the native FD's CLOEXEC.
        int mode = fcntl(slots[i].fd, F_GETFL);
        int access = ((mode & O_ACCMODE) != O_WRONLY ? 0x400 : 0) | ((mode & O_ACCMODE) != O_RDONLY ? 0x800 : 0);
        if (slots[i].slot != i || mode < 0 || slots[i].flags != (0x200 | access) || slots[i].label) return EPROTO;
    }
    void *state = NULL;
    int error = ashell_wasm_aot_prepare_indexed_fork(image, checkpoint, &state);
    if (!error && !state) error = EPROTO;
    if (state) ashell_wasm_aot_release_indexed_fork(state);
    if (!error && output) error = copy_checkpoint(checkpoint, output);
    if (!error) {
        // Mutate only the digest inside the common ASFK store envelope.
        uint8_t byte;
        state = NULL;
        if (pread(checkpoint, &byte, 1, 24) != 1) error = EIO;
        else {
            byte ^= 1;
            if (pwrite(checkpoint, &byte, 1, 24) != 1 ||
                ashell_wasm_aot_prepare_indexed_fork(image, checkpoint, &state) != ENOEXEC || state) error = EPROTO;
        }
        if (state) ashell_wasm_aot_release_indexed_fork(state);
    }
    if (error) { fprintf(stderr, "Dash snapshot preflight: %d\n", error); return error; }
    *handle = &token;
    *pid = 17;
    return 0;
}

__attribute__((used, visibility("default")))
int ashell_worker_reap_indexed_fork(void *handle, int *status) {
    if (handle != &token) return -EINVAL;
    *status = 37 << 8;
    return 1;
}

__attribute__((used, visibility("default")))
void ashell_worker_release_indexed_fork(void *handle) {
    if (handle != &token) abort();
}

int main(int argc, char **argv) {
    if (argc > 2) return 2;
    output = argc == 2 ? argv[1] : NULL;
    initializeEnvironment();
    ios_switchSession("aot-dash-preflight");
    ios_setStreams(stdin, stdout, stderr);
    thread_stdin = stdin;
    thread_stdout = stdout;
    thread_stderr = stderr;
    char *args[] = {"wasm-aot", "-c", "(printf P >&6; exit 37); [ \"$?\" = 37 ]", NULL};
    if (ashell_wasm_aot(3, args) || submissions != 1) return 1;
    puts("aot-dash-preflight-ok");
    return 0;
}
