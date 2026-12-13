// SPDX-License-Identifier: 0BSD
#include "ashell-aot-host.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    uint8_t digest[32];
    if (argc != 4 || strlen(argv[3]) != 2 * sizeof(digest)) return 1;
    for (size_t i = 0; i < sizeof(digest); ++i) {
        char byte[] = {argv[3][2 * i], argv[3][2 * i + 1], 0}, *end;
        unsigned long value = strtoul(byte, &end, 16);
        if (end != byte + 2 || value > 255) return 2;
        digest[i] = (uint8_t)value;
    }
    int image = open(argv[1], O_RDONLY), checkpoint = open(argv[2], O_RDWR);
    if (image < 0 || checkpoint < 0) return 3;
    void *state = NULL;
    int status = ashell_aot_host_prepare(image, checkpoint, digest, &state);
    if (status || !state) return 4;
    ashell_aot_host_release(state);
    if (lseek(image, 0, SEEK_CUR) || lseek(checkpoint, 0, SEEK_CUR)) return 5;
    digest[0] ^= 1;
    state = &status;
    if (ashell_aot_host_prepare(image, checkpoint, digest, &state) != ENOEXEC || state) return 6;
    digest[0] ^= 1;
    if (pwrite(checkpoint, "ASW1", 4, 0) != 4) return 7;
    state = &status;
    if (ashell_aot_host_prepare(image, checkpoint, digest, &state) != ENOEXEC || state) return 8;
    close(checkpoint);
    close(image);
    puts("aot-host-preflight-ok");
    return 0;
}
