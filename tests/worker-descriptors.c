#include <errno.h>
#include <fcntl.h>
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

// Stand-in for the external worker handing ownership to the normal command.
int herdr_worker_take_process_capabilities(struct process_descriptor *entries, size_t capacity, size_t *count,
                                           void **trailer, size_t *size) {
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
