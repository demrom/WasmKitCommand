// SPDX-License-Identifier: 0BSD
// Link with the indexed SJLJ module produced by fork-profile/check-sjlj.sh.
#include "sjlj-indexed.h"
#include "ashell-aot-host.h"
#include "ashell-aot-run.h"
#include <assert.h>
#include <setjmp.h>
#include <stdio.h>
#include <string.h>

struct test_run {
    w2c_sjlj image;
    struct ashell_aot_run driver;
    struct ashell_aot_host host;
    struct w2c_ashell__v1 process;
    struct w2c_wasi__snapshot__preview1 wasi;
    jmp_buf exit;
    int status;
    uint64_t globals[3];
};

static uint8_t *memory(void *context, size_t *size) {
    wasm_rt_memory_t *mem = w2c_sjlj_memory(context);
    *size = mem->size;
    return mem->data;
}
static uint32_t state(void *context) { return w2c_sjlj_asyncify_get_state(context); }
static void unwind(void *context, uint32_t at) { w2c_sjlj_asyncify_start_unwind(context, at); }
static void stop_unwind(void *context) { w2c_sjlj_asyncify_stop_unwind(context); }
static void rewind_image(void *context, uint32_t at) { w2c_sjlj_asyncify_start_rewind(context, at); }
static void stop_rewind(void *context) { w2c_sjlj_asyncify_stop_rewind(context); }
static int enter(void *context) {
    struct test_run *r = context; // image is the first member
    r->status = 0;
    if (!setjmp(r->exit)) w2c_sjlj_0x5Fstart(&r->image);
    return r->status;
}

static int project(void *context, struct ashell_aot_projection *p) {
    struct test_run *r = context;
    static const uint8_t types[3] = {1, 1, 1};
    r->globals[0] = *w2c_sjlj_0x5F_ashell_fork_v1_g0(&r->image);
    r->globals[1] = *w2c_sjlj_0x5F_ashell_fork_v1_g1(&r->image);
    r->globals[2] = *w2c_sjlj_0x5F_ashell_fork_v1_g2(&r->image);
    p->globals = r->globals;
    p->types = types;
    p->global_count = 3;
    p->memory = memory(context, &p->memory_size);
    p->stack = *w2c_sjlj_0x5F_stack_pointer(&r->image);
    return 0;
}

static uint32_t dispatch(void *context, const char *module, const char *name, const uint64_t *args, uint32_t count) {
    struct test_run *r = context;
    assert(!strcmp(module, "ashell_v1") && !strcmp(name, "process_fork") && count == 2);
    return (uint32_t)ashell_aot_fork(&r->driver, (uint32_t)args[0], (uint32_t)args[1]);
}

static void finish(void *context, uint32_t status) {
    struct test_run *r = context;
    r->status = (int)status;
    longjmp(r->exit, 1);
}

static int32_t submit(void *context, const uint8_t *bytes, size_t size);

static void init(struct test_run *r) {
    static const uint8_t digest[32] = {1};
    static const struct ashell_aot_engine engine = {
        enter, state, unwind, stop_unwind, rewind_image, stop_rewind, memory, project,
    };
    r->driver = (struct ashell_aot_run){.instance = &r->image, .engine = &engine, .digest = digest,
                                      .submit = submit, .context = r};
    r->host = (struct ashell_aot_host){r, dispatch, finish};
    r->process.host = r->wasi.host = &r->host;
    wasm2c_sjlj_instantiate(&r->image, &r->process, &r->wasi);
}

static uint32_t u32le(const uint8_t *p) {
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static int32_t submit(void *context, const uint8_t *bytes, size_t size) {
    static struct test_run child;
    static unsigned submissions;
    struct test_run *parent = context;
    assert(++submissions == 1 && !memcmp(bytes, "ASA1", 4) && !memcmp(bytes + 16, "ASFK", 4));
    assert(u32le(bytes + 60) == 3 && u32le(bytes + 64) == 0);
    init(&child);
    size_t memory_size;
    uint8_t *dest = memory(&child.image, &memory_size);
    assert(dest != w2c_sjlj_memory(&parent->image)->data && size == memory_size + 91);
    memcpy(dest, bytes + 91, memory_size);
    *w2c_sjlj_0x5F_ashell_fork_v1_g0(&child.image) = u32le(bytes + 77);
    *w2c_sjlj_0x5F_ashell_fork_v1_g1(&child.image) = u32le(bytes + 82);
    *w2c_sjlj_0x5F_ashell_fork_v1_g2(&child.image) = u32le(bytes + 87);
    *w2c_sjlj_0x5F_stack_pointer(&child.image) = u32le(bytes + 12);
    child.driver.data = u32le(bytes + 4);
    child.driver.length = u32le(bytes + 8);
    rewind_image(&child.image, child.driver.data);
    assert(ashell_aot_run(&child.driver) == 37);
    assert(child.driver.data == 0);
    wasm2c_sjlj_free(&child.image);
    return 17;
}

int main(void) {
    static struct test_run parent;
    wasm_rt_init();
    init(&parent);
    assert(ashell_aot_run(&parent.driver) == 38);
    assert(parent.driver.data == 0);
    wasm2c_sjlj_free(&parent.image);
    wasm_rt_free();
    puts("aot-run-sjlj-ok");
    return 0;
}
