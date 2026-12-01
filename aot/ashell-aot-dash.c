// SPDX-License-Identifier: 0BSD
#include "ashell-aot-host.h"
#include "ashell-aot-run.h"
#include "dash.h"
#include "image.h"
#include "image-bytes.h"
#include "wasm-rt-exceptions.h"
#include "wasm-rt-impl.h"
#include <errno.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

struct dash_run {
    w2c_ashelldash image;
    struct ashell_aot_run driver;
    struct ashell_aot_host imports;
    struct w2c_ashell__v1 process;
    struct w2c_wasi__snapshot__preview1 wasi;
    void *host;
    uint64_t globals[3];
    int exited, status;
};

static const uint8_t types[] = {1, 1, 1};
static uint32_t *global(struct dash_run *r, size_t i) {
    switch (i) {
    case 0: return w2c_ashelldash_0x5F_ashell_fork_v1_g0(&r->image);
    case 1: return w2c_ashelldash_0x5F_ashell_fork_v1_g1(&r->image);
    default: return w2c_ashelldash_0x5F_ashell_fork_v1_g2(&r->image);
    }
}
static wasm_rt_memory_t *mem(struct dash_run *r) { return w2c_ashelldash_memory(&r->image); }
static uint8_t *memory(void *ctx, size_t *size) {
    wasm_rt_memory_t *m = mem(ctx);
    *size = m->size;
    return m->data;
}
static uint32_t state(void *ctx) { return w2c_ashelldash_asyncify_get_state(&((struct dash_run *)ctx)->image); }
static void unwind(void *ctx, uint32_t at) { w2c_ashelldash_asyncify_start_unwind(&((struct dash_run *)ctx)->image, at); }
static void stop_unwind(void *ctx) { w2c_ashelldash_asyncify_stop_unwind(&((struct dash_run *)ctx)->image); }
static void rewind_image(void *ctx, uint32_t at) { w2c_ashelldash_asyncify_start_rewind(&((struct dash_run *)ctx)->image, at); }
static void stop_rewind(void *ctx) { w2c_ashelldash_asyncify_stop_rewind(&((struct dash_run *)ctx)->image); }
static int enter(void *ctx) {
    w2c_ashelldash_0x5Fstart(&((struct dash_run *)ctx)->image);
    return 0;
}

static int run_image(struct dash_run *r, int resume) {
    // Asyncify engine callbacks execute image code between calls to enter.
    // Keep one live jump target covering the entire driver.
    if (wasm_rt_impl_try()) return r->exited ? r->status : 126;
    if (resume) rewind_image(r, r->driver.data);
    return ashell_aot_run(&r->driver);
}

static int project(void *ctx, struct ashell_aot_projection *p) {
    struct dash_run *r = ctx;
    for (size_t i = 0; i < sizeof(types); ++i) r->globals[i] = *global(r, i);
    *p = (struct ashell_aot_projection){
        .memory = mem(r)->data, .memory_size = mem(r)->size,
        .globals = r->globals, .types = types, .global_count = sizeof(types),
        .ends = ashelldash_ends, .table_count = sizeof(ashelldash_ends) / sizeof(*ashelldash_ends) - 1,
        .functions = ashelldash_functions, .function_count = ashelldash_slots,
        .data_segments = ashelldash_data, .element_segments = ashelldash_elements,
        .stack = *w2c_ashelldash_0x5F_stack_pointer(&r->image),
    };
    return 0;
}

static int32_t restore(void *ctx, const void *bytes, intptr_t size,
                       const uint64_t *globals, const uint8_t *kinds, intptr_t count,
                       const uint32_t *ends, intptr_t end_count, const uint32_t *functions, intptr_t slots,
                       uint32_t data, uint32_t length, uint32_t stack) {
    struct dash_run *r = ctx;
    if (!bytes || size < 0 || count != sizeof(types) || !globals || !kinds || memcmp(kinds, types, sizeof(types)) ||
        end_count != sizeof(ashelldash_ends) / sizeof(*ashelldash_ends) || !ends || memcmp(ends, ashelldash_ends, sizeof(ashelldash_ends)) ||
        slots != ashelldash_slots || (slots && (!functions || memcmp(functions, ashelldash_functions, (size_t)slots * sizeof(*functions))))) return ENOEXEC;
    if (!data || data % 4 || length < 8 || length > 65544 || (uint64_t)data + length > (uint64_t)size || stack > (uint64_t)size)
        return ENOEXEC;
    for (size_t i = 0; i < sizeof(types); ++i) if (globals[i] > UINT32_MAX) return ENOEXEC;
    wasm_rt_memory_t *m = mem(r);
    if ((uint64_t)size < m->size || size % 65536) return ENOEXEC;
    if ((uint64_t)size > m->size && wasm_rt_grow_memory(m, ((uint64_t)size - m->size) / 65536) == UINT64_MAX) return ENOMEM;
    memcpy(m->data, bytes, (size_t)size);
    for (size_t i = 0; i < sizeof(types); ++i) *global(r, i) = (uint32_t)globals[i];
    *w2c_ashelldash_0x5F_stack_pointer(&r->image) = stack;
    r->driver.data = data;
    r->driver.length = length;
    return 0;
}

static uint32_t call(void *ctx, const char *module, const char *name, const uint64_t *args, uint32_t count) {
    struct dash_run *r = ctx;
    if (!strcmp(module, "ashell_v1") && !strcmp(name, "process_fork") && count == 2)
        return (uint32_t)ashell_aot_fork(&r->driver, (uint32_t)args[0], (uint32_t)args[1]);
    return ashell_aot_host_call(r->host, mem(r)->data, mem(r)->size, module, name, args, count);
}
static void finish(void *ctx, uint32_t status) {
    struct dash_run *r = ctx;
    r->exited = 1;
    r->status = (int)(status & 255);
    wasm_rt_trap(WASM_RT_TRAP_UNREACHABLE);
}
static int32_t submit(void *ctx, const uint8_t *bytes, size_t size) {
    return ashell_aot_host_submit(((struct dash_run *)ctx)->host, ashelldash_wasm, sizeof(ashelldash_wasm), bytes, size);
}

__attribute__((visibility("default")))
int ashell_wasm_aot_prepare_indexed_fork(int image, int checkpoint, void **continuation) {
    return ashell_aot_host_prepare(image, checkpoint, ashelldash_digest, continuation);
}

__attribute__((visibility("default")))
void ashell_wasm_aot_release_indexed_fork(void *continuation) {
    ashell_aot_host_release(continuation);
}

static int run_dash(void *host, void *context) {
    (void)context;
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    static const struct ashell_aot_engine engine = {enter, state, unwind, stop_unwind, rewind_image, stop_rewind, memory, project};
    struct dash_run r = {.host = host};
    pthread_once(&once, wasm_rt_init);
    wasm_rt_init_thread();
    r.driver = (struct ashell_aot_run){.instance = &r, .engine = &engine, .digest = ashelldash_digest, .submit = submit, .context = &r};
    r.imports = (struct ashell_aot_host){&r, call, finish};
    r.process.host = r.wasi.host = &r.imports;
    // The generator rejects start sections; catch resource traps during instantiation.
    if (wasm_rt_impl_try()) {
        wasm_rt_free_thread();
        return 126;
    }
    wasm2c_ashelldash_instantiate(&r.image, &r.process, &r.wasi);
    int error = ashell_aot_host_restore(r.host, &r, restore);
    int status = !error || error == ENOENT ? run_image(&r, !error) : 126;
    wasm2c_ashelldash_free(&r.image);
    wasm_rt_free_thread();
    return status;
}

int ashell_aot_dash(int argc, char **argv, const char *const *envp, void *state,
                   const int *records, const char *const *labels, size_t count, int cwd) {
    return ashell_aot_host_run(argc, argv, envp, state, records, labels, count, cwd, NULL, run_dash);
}
