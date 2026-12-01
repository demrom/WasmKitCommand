// SPDX-License-Identifier: 0BSD
#include "ashell-aot-snapshot.h"
#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(void) {
    static uint8_t memory[65536] = {[4] = 12, [8] = 20, [20] = 0xf1};
    const uint8_t digest[32] = {[0] = 0x52, [31] = 0x88};
    uint32_t ends[] = {0, 2, 2};
    uint32_t functions[] = {UINT32_MAX, 7};
    const uint64_t globals[] = {0xf1234567, UINT64_C(0xf123456789abcdef)};
    uint8_t types[] = {1, 2};
    struct ashell_aot_projection state = {
        .memory = memory, .memory_size = sizeof(memory), .globals = globals, .types = types,
        .global_count = 2, .ends = ends, .table_count = 2, .functions = functions, .function_count = 2,
        .data_segments = 2, .element_segments = 1, .data = 4, .length = 16, .stack = 32,
    };
    const uint8_t prefix[] = {
        'A', 'S', 'A', '1', 4,0,0,0, 16,0,0,0, 32,0,0,0,
        'A', 'S', 'F', 'K', 1,0,0,0,
        0x52,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0x88,
        0,0,1,0, 2,0,0,0, 2,0,0,0, 2,0,0,0, 1,0,0,0,
        1,0x67,0x45,0x23,0xf1, 2,0xef,0xcd,0xab,0x89,0x67,0x45,0x23,0xf1,
        2,0,0,0, 0xff,0xff,0xff,0xff, 7,0,0,0, 0,0,0,0, 1,1,1,
    };
    uint8_t *bytes = NULL;
    size_t size = 0;
    assert(ashell_aot_snapshot(&state, digest, &bytes, &size) == 0);
    assert(size == sizeof(prefix) + sizeof(memory) && !memcmp(bytes, prefix, sizeof(prefix)));
    assert(!memcmp(bytes + sizeof(prefix), memory, sizeof(memory)));
    free(bytes);
    memory[8] = 24;
    assert(ashell_aot_snapshot(&state, digest, &bytes, &size) == EINVAL && !bytes && !size);
    memory[8] = 20;
    ends[1] = 3;
    assert(ashell_aot_snapshot(&state, digest, &bytes, &size) == EINVAL && !bytes && !size);
    ends[1] = 2;
    functions[1] = 65536;
    assert(ashell_aot_snapshot(&state, digest, &bytes, &size) == EINVAL && !bytes && !size);
    functions[1] = 7;
    types[0] = 3;
    assert(ashell_aot_snapshot(&state, digest, &bytes, &size) == EINVAL && !bytes && !size);
    types[0] = 1;
    state.memory_size = (33u << 20);
    assert(ashell_aot_snapshot(&state, digest, &bytes, &size) == EFBIG && !bytes && !size);
    puts("aot-snapshot-wire-ok");
    return 0;
}
