#include <assert.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stddef.h>
#include <stdio.h>
#include <unistd.h>
void initializeStreams(void);

int main(int argc, char **argv) {
    assert(argc == 3);
    initializeStreams();
    typedef int (*prepare_fork)(int, int, void **);
    typedef void (*release_fork)(void *);
    typedef int (*resume_fork)(int, char **, void *, const int *, const char *const *, ptrdiff_t, int);
    prepare_fork prepare = (prepare_fork)dlsym(RTLD_DEFAULT, "ashell_wasmkit_prepare_indexed_fork");
    release_fork release = (release_fork)dlsym(RTLD_DEFAULT, "ashell_wasmkit_release_indexed_fork");
    resume_fork resume = (resume_fork)dlsym(RTLD_DEFAULT, "wasmkit_with_indexed_process_grant");
    if (!prepare || !release || !resume) {
        fputs("indexed WasmKit exports unavailable\n", stderr);
        return 78;
    }

    // The harness supplies writable copies. Erase them after prepare to make
    // a reopen or deferred parse at commit observable.
    int image = open(argv[1], O_RDWR), snapshot = open(argv[2], O_RDWR);
    assert(image >= 0 && snapshot >= 0);
    assert(lseek(image, 7, SEEK_SET) == 7 && lseek(snapshot, 9, SEEK_SET) == 9);
    // ASW1 frame (16 bytes), ASFK magic and version (8 bytes), then digest.
    const off_t digest = 24;
    unsigned char original;
    assert(pread(snapshot, &original, 1, digest) == 1);
    unsigned char changed = original ^ 1;
    assert(pwrite(snapshot, &changed, 1, digest) == 1);
    void *state = &snapshot;
    assert(prepare(image, snapshot, &state) == ENOEXEC && !state);
    assert(pwrite(snapshot, &original, 1, digest) == 1);
    assert(prepare(image, snapshot, &state) == 0 && state);
    assert(lseek(image, 0, SEEK_CUR) == 7 && lseek(snapshot, 0, SEEK_CUR) == 9);
    assert(ftruncate(image, 0) == 0 && close(image) == 0);
    assert(ftruncate(snapshot, 0) == 0 && close(snapshot) == 0);

    int stream[2];
    assert(pipe(stream) == 0 && fcntl(stream[0], F_SETFL, O_NONBLOCK) == 0);
    char byte = 0;
    assert(read(stream[0], &byte, 1) == -1 && errno == EAGAIN);
    char *guest[] = {"wasmkit", "not-a-host-path.wasm", NULL};
    const int grant[] = {stream[1], 60, FD_CLOEXEC};
    const char *labels[] = {NULL};
    assert(resume(2, guest, NULL, grant, labels, 1, -1) == 126);
    assert(resume(2, guest, state, grant, labels, 1, -1) == 110);
    release(state);
    assert(close(stream[1]) == 0);
    assert(read(stream[0], &byte, 1) == 1 && byte == 'P');
    assert(read(stream[0], &byte, 1) == 0 && close(stream[0]) == 0);
    puts("indexed exact-grant resume: exit 110, slot 60 P then EOF");
    return 0;
}
