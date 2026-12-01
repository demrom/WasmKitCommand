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

// Swift command runtime entry points. The instance's current memory is
// borrowed until ashell_aot_host_call returns, including after memory.grow.
int32_t ashell_aot_host_open(int32_t argc, char **argv, const char *const *envp, void **context);
void ashell_aot_host_close(void *context);
uint32_t ashell_aot_host_call(void *context, void *memory, intptr_t size,
                              const char *module, const char *name,
                              const uint64_t *arguments, uint32_t count);

int32_t ashell_aot_host_prepare(int32_t image, int32_t checkpoint, const uint8_t expected_sha256[32], void **continuation);
int32_t ashell_aot_host_submit(void *context, const uint8_t *image, intptr_t image_size,
                              const uint8_t *checkpoint, intptr_t checkpoint_size);

// A null table entry is UINT32_MAX. Table N occupies functions[ends[N]..ends[N+1]);
// the callback borrows every vector and the memory only until it returns.
typedef int32_t (*ashell_aot_restore)(void *instance, const void *memory, intptr_t size,
    const uint64_t *globals, const uint8_t *types, intptr_t global_count,
    const uint32_t *ends, intptr_t end_count, const uint32_t *functions, intptr_t function_count,
    uint32_t data, uint32_t length);
int32_t ashell_aot_host_restore(void *context, void *instance, ashell_aot_restore restore);

struct w2c_ashell__v1 { struct ashell_aot_host *host; };
struct w2c_wasi__snapshot__preview1 { struct ashell_aot_host *host; };

#endif
