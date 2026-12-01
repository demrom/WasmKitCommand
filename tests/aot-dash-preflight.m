// SPDX-License-Identifier: 0BSD
// Intercept only broker submission. Actual worker preflight still parses the
// held image and snapshot through the real Swift framework entry point.
#include "ashell-aot-host.h"
#include <ios_system/ios_system.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int ashell_wasm_aot(int argc, char **argv);
int ashell_wasm_aot_prepare_indexed_fork(int image, int checkpoint, void **continuation);
void ashell_wasmkit_release_indexed_fork(void *continuation);

static int submissions;

static int held(const uint8_t *bytes, intptr_t size) {
    char name[] = "/tmp/ashell-aot-preflight.XXXXXXXX";
    int fd = mkstemp(name);
    if (fd < 0) return -1;
    unlink(name);
    for (intptr_t offset = 0; offset < size;) {
        ssize_t n = write(fd, bytes + offset, (size_t)(size - offset));
        if (n <= 0) { close(fd); return -1; }
        offset += n;
    }
    return fd;
}

int32_t ashell_aot_host_submit(void *context, const uint8_t *image, intptr_t image_size,
                              const uint8_t *checkpoint, intptr_t checkpoint_size) {
    (void)context;
    ++submissions;
    int image_fd = held(image, image_size), snapshot_fd = held(checkpoint, checkpoint_size);
    void *continuation = NULL;
    int error = ashell_wasm_aot_prepare_indexed_fork(image_fd, snapshot_fd, &continuation);
    if (!error && continuation) {
        ashell_wasmkit_release_indexed_fork(continuation);
        // ASFK digest starts at byte 24 of the ASA1 envelope.
        const uint8_t wrong = checkpoint[24] ^ 1;
        continuation = NULL;
        if (pwrite(snapshot_fd, &wrong, 1, 24) != 1 ||
            ashell_wasm_aot_prepare_indexed_fork(image_fd, snapshot_fd, &continuation) != ENOEXEC || continuation) {
            if (continuation) ashell_wasmkit_release_indexed_fork(continuation);
            error = EPROTO;
        }
    } else if (!error) error = EPROTO;
    close(image_fd);
    close(snapshot_fd);
    if (error) fprintf(stderr, "Dash snapshot preflight: %d\n", error);
    return error ? -58 : 17;
}

int main(void) {
    static const char session[] = "aot-dash-preflight";
    initializeEnvironment();
    ios_switchSession(session);
    ios_setStreams(stdin, stdout, stderr);
    thread_stdin = stdin;
    thread_stdout = stdout;
    thread_stderr = stderr;
    char *args[] = {"wasm-aot", "-c", "true & [ \"$!\" = 17 ]", NULL};
    if (ashell_wasm_aot(3, args) || submissions != 1) return 1;
    puts("aot-dash-preflight-ok");
    return 0;
}
