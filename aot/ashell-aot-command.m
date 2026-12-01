// SPDX-License-Identifier: 0BSD
#import <Foundation/Foundation.h>
#import <ios_system/ios_system.h>
#include <stdlib.h>

int ashell_aot_dash(int argc, char **argv, const char *const *envp);

__attribute__((visibility("default")))
int ashell_wasm_aot(int argc, char **argv) {
    @autoreleasepool {
        NSArray<NSString *> *environment = environmentAsArray();
        if (environment.count > 4096) return 126;
        const char **entries = calloc(environment.count + 1, sizeof(*entries));
        if (!entries) return 126;
        for (NSUInteger i = 0; i < environment.count; ++i) entries[i] = environment[i].UTF8String;
        int status = ashell_aot_dash(argc, argv, entries);
        free(entries);
        return status;
    }
}
