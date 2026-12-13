// SPDX-License-Identifier: 0BSD
#ifndef ASHELL_AOT_SNAPSHOT_H
#define ASHELL_AOT_SNAPSHOT_H

#include <stddef.h>
#include <stdint.h>

struct ashell_aot_projection {
    const uint8_t *memory;
    size_t memory_size;
    const uint64_t *globals;
    const uint8_t *types;
    size_t global_count;
    // ends[0] == 0; table i is functions[ends[i]..ends[i + 1]).
    const uint32_t *ends;
    size_t table_count;
    const uint32_t *functions;
    size_t function_count;
    uint32_t data_segments, element_segments;
    uint32_t data, length, stack;
};

// Encode the bounded ASA1 envelope and ASFK v1 store. Returns a Darwin
// errno on failure. The caller owns *bytes and frees it with free().
int ashell_aot_snapshot(const struct ashell_aot_projection *projection,
                        const uint8_t digest[32], uint8_t **bytes, size_t *size);

#endif
