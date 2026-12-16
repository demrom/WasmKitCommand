#import <Foundation/Foundation.h>
#import <ios_system/ios_system.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

extern int wasmkit(int, char **);
static int checkpoints, readCheckpoints;

// The wrapper is real. These exports stand in for the embedding worker.
__attribute__((used, visibility("default"))) void herdr_worker_guest_checkpoint(void) {
    ++checkpoints;
}
__attribute__((used, visibility("default"))) void herdr_worker_guest_wait_readable(int fd) {
    struct stat identity;
    if (fstat(fd, &identity) == 0 && S_ISFIFO(identity.st_mode)) ++readCheckpoints;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2) return 64;
        int input[2];
        if (pipe(input) || write(input[1], "K", 1) != 1 || close(input[1])) return 65;
        FILE *stream = fdopen(input[0], "r");
        if (!stream) return 65;
        static const char session[] = "worker-checkpoint";
        initializeEnvironment();
        ios_switchSession(session);
        ios_setContext(session);
        thread_stdin = stream;
        thread_stdout = stdout;
        thread_stderr = stderr;
        char *args[] = {"wasmkit", argv[1], NULL};
        int result = wasmkit(2, args);
        if (result) return result;
        printf("worker checkpoints: preview1=%d read=%d\n", checkpoints, readCheckpoints);
        return checkpoints >= 1 && readCheckpoints == 1 ? 0 : 66;
    }
}
