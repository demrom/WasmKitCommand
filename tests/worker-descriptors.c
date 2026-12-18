#include <assert.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

struct process_descriptor {
    int fd;
    int slot;
    int flags;
};

static int held_cwd = -1;
static int owned = -1;
static struct stat owned_identity;
static int transferred[3];
static struct stat transferred_identities[3];

static int same_file(const struct stat *a, const struct stat *b) {
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino;
}

static void verify_ownership(void) {
    struct stat current;
    if (fstat(owned, &current) != 0 || !same_file(&current, &owned_identity)) {
        fputs("command closed an unreturned host descriptor\n", stderr);
        _Exit(76);
    }
    for (size_t i = 0; i < 3; ++i) {
        int status = fstat(transferred[i], &current);
        // Ignore reuse of the number by a different object, not the leaked original.
        if (status == 0 ? same_file(&current, &transferred_identities[i]) : errno != EBADF) {
            fputs("command did not close a transferred descriptor\n", stderr);
            _Exit(77);
        }
    }
    close(owned);
    close(held_cwd);
}

int herdr_worker_duplicate_process_cwd(int *fd) {
    if (held_cwd < 0) return ESRCH;
    *fd = fcntl(held_cwd, F_DUPFD_CLOEXEC, 0);
    return *fd < 0 ? errno : 0;
}

int check_explicit_process_grant(int argc, char **argv) {
    typedef int (*run_exact)(int, char **, int, const int *, const char *const *, ptrdiff_t, int);
    run_exact run = (run_exact)dlsym(RTLD_DEFAULT, "wasmkit_with_exact_process_grant");
    if (!run) {
        fputs("held process grant export unavailable\n", stderr);
        return 78;
    }
    assert(argc == 2);
    int image = open(argv[1], O_RDONLY | O_CLOEXEC);
    int file = open("input", O_RDONLY | O_CLOEXEC);
    int cwd = open("cwd", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    assert(image >= 0 && file >= 0 && cwd >= 0);
    assert(rename("cwd", "moved") == 0 && rename("replacement", "cwd") == 0);
    assert(lseek(image, 1, SEEK_SET) == 1);
    int root = open("cwd", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    assert(root >= 0);
    int records[] = {file, 8, FD_CLOEXEC | 0x600, file, 9, 0x600, cwd, 2, 0x100, cwd, 5, 0x100, root, 6, 0x100};
    const char *labels[] = {NULL, NULL, ".", "/work", "/"};
    argv[1] = "missing-image.wasm";
    int status = run(argc, argv, image, records, labels, getenv("TEST_ABSOLUTE_GRANT") ? 5 : 3, cwd);
    close(root);
    assert(lseek(image, 0, SEEK_CUR) == 1);
    assert(fcntl(cwd, F_GETFD) >= 0 && fcntl(file, F_GETFD) >= 0);
    close(image);
    close(file);
    close(cwd);
    return status;
}

// Stand-in for the external worker handing ownership to the normal command.
int herdr_worker_take_process_capabilities(struct process_descriptor *entries, size_t capacity, size_t *count,
                                           void **trailer, size_t *size) {
    if (getenv("TEST_EXPLICIT_WORKER_GRANT")) _Exit(80); // Exact grants never consult ambient worker state.
    const char *kind = getenv("TEST_WORKER_GRANT");
    if (!kind) return ESRCH;
    if (strcmp(kind, "streams") == 0) {
        // Streams-only header without a directory record.
        const unsigned char encoded[] = {0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff};
        *trailer = malloc(sizeof encoded);
        if (!*trailer) return ENOMEM;
        memcpy(*trailer, encoded, sizeof encoded);
        *size = sizeof encoded;
        *count = 0;
        return 0;
    }
    if (capacity < 4) return ERANGE;
    int file = -1;
    int alias = -1;
    int directory = -1;
    void *metadata = NULL;
    int result = EIO;
    file = open("input", O_RDONLY | O_CLOEXEC);
    if (file < 0) goto fail;
    alias = fcntl(file, F_DUPFD_CLOEXEC, 0);
    if (alias < 0) goto fail;
    held_cwd = open("cwd", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (held_cwd < 0) goto fail;
    directory = fcntl(held_cwd, F_DUPFD_CLOEXEC, 0);
    if (directory < 0 || rename("cwd", "moved") != 0 || rename("replacement", "cwd") != 0) goto fail;
    char scratch[] = "unreturned.XXXXXX";
    owned = mkstemp(scratch);
    if (owned < 0 || unlink(scratch) != 0 || fstat(owned, &owned_identity) != 0) goto fail;

    // Exact table header, then directory slot 2 with preopen label ".".
    const unsigned char encoded[] = {
        0xff, 0xff, 0xff, 0xff, 0xfe, 0xff, 0xff, 0xff,
        2, 0, 0, 0, 2, 0, 0, 0, '.', 0,
    };
    metadata = malloc(sizeof encoded);
    if (!metadata) goto fail;
    memcpy(metadata, encoded, sizeof encoded);
    transferred[0] = file;
    transferred[1] = alias;
    transferred[2] = directory;
    for (size_t i = 0; i < 3; ++i) {
        if (fstat(transferred[i], &transferred_identities[i]) != 0) goto fail;
    }
    if (atexit(verify_ownership) != 0) goto fail;
    entries[0] = (struct process_descriptor){file, 8, FD_CLOEXEC | 0x100};
    entries[1] = (struct process_descriptor){alias, 9, 0x100};
    entries[2] = (struct process_descriptor){directory, 2, 0};
    entries[3] = (struct process_descriptor){owned, 11, 0}; // Beyond returned count.
    *trailer = metadata;
    *size = sizeof encoded;
    *count = 3; // No stdio or legacy preopens.
    return 0;

fail:
    free(metadata);
    if (owned >= 0) close(owned);
    if (directory >= 0) close(directory);
    if (held_cwd >= 0) close(held_cwd);
    held_cwd = -1;
    if (alias >= 0) close(alias);
    if (file >= 0) close(file);
    return result;
}

// Stand in for the external worker broker. The child runs through the public
// spawn exports with no continuation and only its inherited grant.
struct grant_slot {
    struct process_descriptor entry;
    const char *label;
};

// Own the submitted inputs until wait, after all borrowed Swift buffers expire.
struct pending_spawn {
    int image, directory, records[6], interrupted;
    char *argv[4], *label, *environment;
};

static int copy_fd(int fd) {
    int copy = fcntl(fd, F_DUPFD_CLOEXEC, 5);
    assert(copy >= 0);
    return copy;
}

int ashell_worker_submit_indexed_spawn(const char *const *argv, const char *cwd,
        const char *const *env, const struct grant_slot *slots, size_t count,
        int directory, int image, void **job, int *pid) {
    (void)cwd;
    assert(!strcmp(argv[0], "wasmkit") && !strcmp(argv[1], "alias") && !strcmp(argv[2], "two words") && !argv[3]);
    assert(!strcmp(env[0], "K=V") && !env[1]);
    assert(count == 2 && slots[0].entry.slot == 2 && !strcmp(slots[0].label, "."));
    assert(slots[1].entry.slot == 7 && !(slots[1].entry.flags & FD_CLOEXEC));
    struct pending_spawn *pending = calloc(1, sizeof *pending);
    assert(pending);
    pending->image = copy_fd(image);
    pending->directory = copy_fd(directory);
    for (size_t i = 0; i < 3; i++) {
        pending->argv[i] = strdup(argv[i]);
        assert(pending->argv[i]);
    }
    pending->environment = strdup(env[0]);
    assert(pending->environment);
    pending->label = strdup(slots[0].label);
    assert(pending->label && !slots[1].label);
    for (size_t i = 0; i < count; i++) {
        pending->records[3*i] = copy_fd(slots[i].entry.fd);
        pending->records[3*i+1] = slots[i].entry.slot;
        pending->records[3*i+2] = slots[i].entry.flags;
    }
    *job = pending;
    *pid = 42;
    return 0;
}

int ashell_worker_submit_indexed_spawn_with_setup(const char *const *argv, const char *cwd,
        const char *const *env, const struct grant_slot *slots, size_t count,
        int directory, int image, const uint32_t setup[6], void **job, int *pid) {
    const uint32_t expected[] = {1, 0, 2, 0, 1, 0};
    assert(setup && !memcmp(setup, expected, sizeof expected));
    return ashell_worker_submit_indexed_spawn(argv, cwd, env, slots, count, directory, image, job, pid);
}

// Run each fork through the exported prepare and resume boundary. The guest
// waits for its own child, so each level must return a distinct receipt.
static int fork_status[2];
static int fork_depth;

int ashell_worker_submit_indexed_fork(const char *const *argv, const char *cwd,
        const char *const *env, const struct grant_slot *slots, size_t count,
        int directory, int image, int checkpoint, void **job, int *pid) {
    (void)cwd;
    (void)env;
    int (*prepare)(int, int, void **) = dlsym(RTLD_DEFAULT, "ashell_wasmkit_prepare_indexed_fork");
    int (*run)(int, char **, void *, const int *, const char *const *, ptrdiff_t, int) =
        dlsym(RTLD_DEFAULT, "wasmkit_with_indexed_process_grant");
    void (*release)(void *) = dlsym(RTLD_DEFAULT, "ashell_wasmkit_release_indexed_fork");
    assert(prepare && run && release && fork_depth < 2 && count <= 8);
    int records[24];
    const char *labels[8];
    for (size_t i = 0; i < count; ++i) {
        records[3*i] = slots[i].entry.fd;
        records[3*i+1] = slots[i].entry.slot;
        records[3*i+2] = slots[i].entry.flags;
        labels[i] = slots[i].label;
    }
    void *state = NULL;
    assert(prepare(image, checkpoint, &state) == 0 && state);
    int level = fork_depth++;
    int code = run(2, (char **)argv, state, records, labels, count, directory);
    --fork_depth;
    release(state);
    fork_status[level] = (code & 255) << 8;
    *job = &fork_status[level];
    *pid = 43 + level;
    return 0;
}

int ashell_worker_signal_indexed_fork(void *job, int number) {
    struct pending_spawn *pending = job;
    if (number != SIGINT) return ENOTSUP;
    pending->interrupted = 1;
    return 0;
}

int ashell_worker_reap_indexed_fork(void *job, int *status) {
    if (job == &fork_status[0] || job == &fork_status[1]) {
        *status = *(int *)job;
        return 1;
    }
    struct pending_spawn *pending = job;
    assert(pending->interrupted);
    int (*prepare)(int, int, void **) = dlsym(RTLD_DEFAULT, "ashell_wasmkit_prepare_indexed_spawn");
    int (*run)(int, char **, void *, const int *, const char *const *, ptrdiff_t, int) =
        dlsym(RTLD_DEFAULT, "wasmkit_with_spawn_process_grant");
    void (*release)(void *) = dlsym(RTLD_DEFAULT, "ashell_wasmkit_release_indexed_spawn");
    assert(prepare && run && release);
    void *state = NULL;
    int error = prepare(pending->image, -1, &state);
    close(pending->image);
    pending->image = -1;
    assert(!error && state);
    const char *labels[] = {pending->label, NULL};
    // The test host reads its environment through NSProcessInfo. Temporarily
    // install the submitted variable while the delayed child is running.
    const char *old = getenv("K");
    char *saved = old ? strdup(old) : NULL;
    assert(!old || saved);
    assert(!putenv(pending->environment));
    *status = run(3, pending->argv, state, pending->records, labels, 2, pending->directory) << 8;
    if (saved) {
        assert(!setenv("K", saved, 1));
        free(saved);
    } else {
        assert(!unsetenv("K"));
    }
    release(state);
    return 1;
}

void ashell_worker_release_indexed_fork(void *job) {
    if (job == &fork_status[0] || job == &fork_status[1]) return;
    struct pending_spawn *pending = job;
    if (pending->image >= 0) close(pending->image);
    close(pending->directory);
    close(pending->records[0]);
    close(pending->records[3]);
    free(pending->label);
    free(pending->environment);
    for (size_t i = 0; i < 3; i++) free(pending->argv[i]);
    free(pending);
}

int ashell_scene_open_indexed_preopens(int *cwd, int *root) {
    *cwd = open("cwd", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (*cwd < 0) return errno;
    *root = openat(*cwd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (*root >= 0) return 0;
    int error = errno;
    close(*cwd);
    return error;
}

// A worker can receive an interrupt between polls and during an exec lookup.
int ashell_worker_process_control(int operation, int target, int value) {
    static int interest, pending;
    if (operation != 12) return -ENOTSUP;
    if (getenv("TEST_LEGACY_WORKER")) return -EINVAL;
    if (target || value < 0 || value > 3) return -EINVAL;
    // Reject the first unsubscribe without consuming the caller's signal.
    static int rejected;
    if (interest && !value && !rejected) {
        rejected = 1;
        return -EINVAL;
    }
    // A directed INT just before the new image's first poll must be
    // rejected unless the previous subscription leaked across exec.
    if (interest & 1) pending |= 1;
    int delivered = pending;
    pending = 0;
    interest = value;
    if (interest & 1) pending |= 1;
    return delivered;
}

int ashell_host_process_control(int operation, int target, int value) {
    // A scene sharing the process must never consume the worker's poll.
    if (operation == 12) return -EINVAL;
    static int mask = 0022;
    if (operation == 0) return getpid();
    if (operation != 7) return -ENOTSUP;
    if (target == 1 && value == 0) return mask;
    if (target != 0) return -EINVAL;
    int previous = mask;
    mask = value & 0777;
    return previous;
}
