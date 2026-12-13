// SPDX-License-Identifier: 0BSD
#include "aot-imports-image.h"
#include "ashell-aot-host.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint32_t call(void *context, const char *module, const char *name,
                     const uint64_t *arguments, uint32_t count) {
    unsigned *calls = context;
    switch (++*calls) {
    case 1:
        assert(!strcmp(module, "ashell_v1") && !strcmp(name, "process_has_cwd"));
        assert(count == 0 && arguments == NULL);
        return 1;
    case 2:
        assert(!strcmp(module, "wasi_snapshot_preview1") && !strcmp(name, "fd_seek"));
        assert(count == 4 && arguments[0] == UINT32_MAX && arguments[1] == UINT64_C(0xf123456789abcdef));
        assert(arguments[2] == 2 && arguments[3] == 28);
        return UINT32_C(0xf0000025);
    default:
        abort();
    }
}

static void finish(void *context, uint32_t status) {
    assert(*(unsigned *)context == 2);
    if (status == 37) puts("aot-import-bits-ok");
    exit((int)status);
}

int main(void) {
    unsigned calls = 0;
    struct ashell_aot_host host = {&calls, call, finish};
    struct w2c_ashell__v1 ashell = {&host};
    struct w2c_wasi__snapshot__preview1 wasi = {&host};
    w2c_importtest instance;
    wasm_rt_init();
    wasm2c_importtest_instantiate(&instance, &ashell, &wasi);
    w2c_importtest_0x5Fstart(&instance);
    return 3;
}
