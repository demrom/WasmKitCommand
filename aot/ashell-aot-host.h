// SPDX-License-Identifier: 0BSD
#ifndef ASHELL_AOT_HOST_H
#define ASHELL_AOT_HOST_H

#include <stdint.h>

// Import calls are synchronous. The caller owns both the context and the
// temporary argument vector. Values are passed as raw bits, not C varargs.
struct ashell_aot_host {
    void *context;
    uint32_t (*call)(void *context, const char *module, const char *name,
                     const uint64_t *arguments, uint32_t count);
    // C callback: finish this command without unwinding a Swift host frame.
    void (*exit)(void *context, uint32_t code);
};

struct w2c_ashell__v1 { struct ashell_aot_host *host; };
struct w2c_wasi__snapshot__preview1 { struct ashell_aot_host *host; };

#endif
