// SPDX-License-Identifier: 0BSD
#ifndef ASHELL_AOT_RUN_H
#define ASHELL_AOT_RUN_H

#include "ashell-aot-snapshot.h"

struct ashell_aot_engine {
    int (*enter)(void *instance);
    uint32_t (*state)(void *instance);
    void (*unwind)(void *instance, uint32_t data);
    void (*stop_unwind)(void *instance);
    void (*rewind)(void *instance, uint32_t data);
    void (*stop_rewind)(void *instance);
    // Return mutable memory for the fork import; optionally project globals
    // and stable table indices after unwind has returned to the driver.
    uint8_t *(*memory)(void *instance, size_t *size);
    int (*project)(void *instance, struct ashell_aot_projection *projection);
};

struct ashell_aot_run {
    void *instance;
    const struct ashell_aot_engine *engine;
    const uint8_t *digest;
    int32_t (*submit)(void *context, const uint8_t *bytes, size_t size);
    void *context;
    // Zero-initialize before first entry. For a freshly restored child, set
    // data and length, then start rewind before entering this driver.
    uint32_t data, length;
    int32_t fork_result;
};

int32_t ashell_aot_fork(struct ashell_aot_run *run, uint32_t data, uint32_t length);
int ashell_aot_run(struct ashell_aot_run *run);

#endif
