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

// Borrow both descriptors during validation. Success returns owned state.
int ashell_aot_host_prepare(int image, int checkpoint, const uint8_t digest[32], void **state);
void ashell_aot_host_release(void *state);

// Borrow the exact worker grant and prepared state for one synchronous native entry.
// NULL records and labels with zero count mean every guest slot starts closed.
// The callback must contain any native traps; it must return across Swift frames.
typedef int (*ashell_aot_entry)(void *host, void *context);
int ashell_aot_host_run(int argc, char **argv, const char *const *env, void *state,
                        const int *records, const char *const *labels, intptr_t count, int cwd,
                        void *context, ashell_aot_entry entry);
uint32_t ashell_aot_host_call(void *host, void *memory, intptr_t memory_size, const char *module,
                              const char *name, const uint64_t *arguments, uint32_t count);
int32_t ashell_aot_host_submit(void *host, const uint8_t *image, intptr_t image_size,
                               const uint8_t *checkpoint, intptr_t checkpoint_size);
typedef int (*ashell_aot_restore)(void *instance, const void *memory, intptr_t memory_size,
    const uint64_t *globals, const uint8_t *types, intptr_t global_count,
    const uint32_t *ends, intptr_t end_count, const uint32_t *functions, intptr_t function_count,
    uint32_t data, uint32_t length, uint32_t stack);
int ashell_aot_host_restore(void *host, void *instance, ashell_aot_restore restore);

#endif
