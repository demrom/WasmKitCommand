// SPDX-License-Identifier: 0BSD
#include "ashell-aot-snapshot.h"
#include <errno.h>
#include <stdlib.h>
#include <string.h>

static uint32_t get32(const uint8_t *p) {
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static void put(uint8_t **p, uint64_t word, unsigned width) {
    for (unsigned i = 0; i < width; ++i, word >>= 8) *(*p)++ = (uint8_t)word;
}

int ashell_aot_snapshot(const struct ashell_aot_projection *p,
                        const uint8_t digest[32], uint8_t **bytes, size_t *size) {
    enum { page = 65536, budget = 65536, max_memory = 32 * 1024 * 1024 };
    if (!bytes || !size) return EINVAL;
    *bytes = NULL;
    *size = 0;
    if (!p || !digest || !p->memory || (p->global_count && (!p->globals || !p->types)) ||
        (p->table_count && !p->ends) || (p->function_count && !p->functions)) return EINVAL;
    if (p->memory_size > max_memory || p->global_count > budget || p->table_count > budget ||
        p->function_count > budget || p->data_segments > budget || p->element_segments > budget) return EFBIG;
    if (p->memory_size % page || !p->data || p->data % 4 || p->length < 8 || p->length > page + 8 ||
        (uint64_t)p->data + p->length > p->memory_size || p->stack > p->memory_size) return EINVAL;
    const uint8_t *frame = p->memory + p->data;
    uint32_t cursor = get32(frame), limit = get32(frame + 4);
    if (cursor < p->data + 8 || cursor > limit || limit != p->data + p->length) return EINVAL;
    if (p->table_count ? (p->ends[0] != 0 || p->ends[p->table_count] != p->function_count) : p->function_count != 0) return EINVAL;
    for (size_t i = 0; i < p->table_count; ++i) {
        if (p->ends[i] > p->ends[i + 1]) return EINVAL;
    }
    for (size_t i = 0; i < p->function_count; ++i) {
        if (p->functions[i] >= budget && p->functions[i] != UINT32_MAX) return EINVAL;
    }
    size_t total = 76 + 4 * (p->table_count + p->function_count) + p->data_segments + p->element_segments + p->memory_size;
    for (size_t i = 0; i < p->global_count; ++i) {
        if (p->types[i] == 1 && p->globals[i] <= UINT32_MAX) total += 5;
        else if (p->types[i] == 2) total += 9;
        else return EINVAL;
    }
    uint8_t *out = malloc(total);
    if (!out) return ENOMEM;
    memcpy(out, "ASA1", 4);
    uint8_t *at = out + 4;
    put(&at, p->data, 4);
    put(&at, p->length, 4);
    put(&at, p->stack, 4);
    memcpy(at, "ASFK", 4);
    at += 4;
    put(&at, 1, 4);
    memcpy(at, digest, 32);
    at += 32;
    put(&at, p->memory_size, 4);
    put(&at, p->global_count, 4);
    put(&at, p->table_count, 4);
    put(&at, p->data_segments, 4);
    put(&at, p->element_segments, 4);
    for (size_t i = 0; i < p->global_count; ++i) {
        *at++ = p->types[i];
        put(&at, p->globals[i], p->types[i] == 1 ? 4 : 8);
    }
    for (size_t i = 0; i < p->table_count; ++i) {
        put(&at, p->ends[i + 1] - p->ends[i], 4);
        for (uint32_t slot = p->ends[i]; slot < p->ends[i + 1]; ++slot) put(&at, p->functions[slot], 4);
    }
    // The producer excludes passive segments and runtime initialization.
    size_t segments = p->data_segments + p->element_segments;
    memset(at, 1, segments);
    memcpy(at + segments, p->memory, p->memory_size);
    *bytes = out;
    *size = total;
    return 0;
}
