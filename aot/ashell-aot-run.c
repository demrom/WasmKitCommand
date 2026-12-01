// SPDX-License-Identifier: 0BSD
#include "ashell-aot-run.h"
#include <errno.h>
#include <stdlib.h>

static void write32(uint8_t *p, uint32_t value) {
    for (unsigned i = 0; i < 4; ++i, value >>= 8) p[i] = (uint8_t)value;
}

int32_t ashell_aot_fork(struct ashell_aot_run *run, uint32_t data, uint32_t length) {
    const struct ashell_aot_engine *e = run->engine;
    switch (e->state(run->instance)) {
    case 2:
        if (data != run->data || length != run->length) return -28;
        e->stop_rewind(run->instance);
        run->data = run->length = 0;
        return run->fork_result;
    case 0: {
        size_t size = 0;
        uint8_t *memory = e->memory(run->instance, &size);
        if (!memory || !data || data % 4 || length < 8 || length > 65544 || (uint64_t)data + length > size) return -28;
        run->data = data;
        run->length = length;
        write32(memory + data, data + 8);
        write32(memory + data + 4, data + length);
        e->unwind(run->instance, data);
        return 0;
    }
    default: return -28;
    }
}

static int32_t capture(struct ashell_aot_run *run) {
    struct ashell_aot_projection projection = {0};
    int error = run->engine->project(run->instance, &projection);
    if (error) return -58;
    projection.data = run->data;
    projection.length = run->length;
    uint8_t *bytes = NULL;
    size_t size = 0;
    error = ashell_aot_snapshot(&projection, run->digest, &bytes, &size);
    if (error) return error == ENOMEM ? -48 : error == EFBIG ? -22 : -28;
    int32_t result = run->submit(run->context, bytes, size);
    free(bytes);
    return result == 0 ? -29 : result;
}

int ashell_aot_run(struct ashell_aot_run *run) {
    const struct ashell_aot_engine *e = run->engine;
    for (;;) {
        int status = e->enter(run->instance);
        uint32_t state = e->state(run->instance);
        if (!state) return status;
        if (state != 1 || status || !run->data) return 126;
        e->stop_unwind(run->instance);
        run->fork_result = capture(run);
        // An admission failure is a fork errno in the suspended parent, not
        // an error that prevents unwinding or that replays guest effects.
        e->rewind(run->instance, run->data);
    }
}
