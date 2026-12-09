/* ROM image of the VERSION 2 accelerator: rom_map.txt rows are "name w_off w_bytes b_off b_bytes", W_BASE = w_off, B_BASE = b_off */
#ifndef ROM_MAP_H
#define ROM_MAP_H

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* offsets of a conv layer in the ROM image, 0 on success, -1 if the file or the name is missing */
static inline int rom_map_lookup(const char *dir, const char *name, uint32_t *w_off, uint32_t *w_bytes, uint32_t *b_off) {
    char path[512], line[256], n[32];
    unsigned long wo, wb, bo, bb;
    snprintf(path, sizeof path, "%s/rom_map.txt", dir);
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    int found = -1;
    while (found < 0 && fgets(line, sizeof line, f))
        if (line[0] != '#' && sscanf(line, "%31s %lu %lu %lu %lu", n, &wo, &wb, &bo, &bb) == 5 && !strcmp(n, name)) {
            *w_off = (uint32_t)wo;
            *w_bytes = (uint32_t)wb;
            *b_off = (uint32_t)bo;
            found = 0;
        }
    fclose(f);
    return found;
}

/* a .mem file as int8 (bits = 8) or int32 (bits = 32), malloc'ed, *n = number of values, NULL if missing or empty */
static inline void *rom_read_mem(const char *path, int bits, size_t *n) {
    FILE *f = fopen(path, "r");
    if (!f) return NULL;
    size_t cap = 1024, cnt = 0;
    void *buf = malloc(cap * (bits / 8));
    unsigned v;
    while (buf && fscanf(f, "%x", &v) == 1) {
        if (cnt == cap) {
            cap *= 2;
            void *bigger = realloc(buf, cap * (bits / 8));
            if (!bigger) {
                free(buf);
                buf = NULL;
                break;
            }
            buf = bigger;
        }
        if (bits == 8) ((int8_t *)buf)[cnt++] = (int8_t)(uint8_t)v;
        else ((int32_t *)buf)[cnt++] = (int32_t)(uint32_t)v;
    }
    fclose(f);
    if (!cnt || !buf) {
        free(buf);
        return NULL;
    }
    *n = cnt;
    return buf;
}

#endif
