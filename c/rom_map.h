/* ROM images of the VERSION 2 and 3 accelerator: rom_map.txt rows are "name w_off w_bytes b_off b_bytes w16_off"
 * VERSION 2: W_BASE = w_off, B_BASE = b_off (byte offsets), VERSION 3: W_BASE = w16_off (a word index into w16_rom.mem), B_BASE = b_off */
#ifndef ROM_MAP_H
#define ROM_MAP_H

#include <ctype.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* offsets of a conv layer in the ROM image, 0 on success, -1 if the file or the name is missing
 * w16_off may be NULL, if it is not, the 6th column must exist (-1 if the file has only five) */
static inline int rom_map_lookup(const char *dir, const char *name, uint32_t *w_off, uint32_t *w_bytes, uint32_t *b_off, uint32_t *w16_off) {
    char path[512], line[256], n[32];
    unsigned long wo, wb, bo, bb, w16 = 0;
    snprintf(path, sizeof path, "%s/rom_map.txt", dir);
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    int found = -1;
    while (found < 0 && fgets(line, sizeof line, f)) {
        if (line[0] == '#') continue;
        int got = sscanf(line, "%31s %lu %lu %lu %lu %lu", n, &wo, &wb, &bo, &bb, &w16);
        if (got >= 5 && !strcmp(n, name) && (!w16_off || got == 6)) {
            *w_off = (uint32_t)wo;
            *w_bytes = (uint32_t)wb;
            *b_off = (uint32_t)bo;
            if (w16_off) *w16_off = (uint32_t)w16;
            found = 0;
        }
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

/* w16_rom.mem: one line of 288 hex digits per word, the first byte on the line is byte 143, so byte l * 9 + t of a word
 * (lane l, tap t) is the pair at digit 2 * (143 - l * 9 - t); malloc'ed, *n_words * 144 bytes, NULL if the file is
 * missing or empty or a line has other than 288 hex digits */
static inline int8_t *rom_read_w16(const char *path, size_t *n_words) {
    FILE *f = fopen(path, "r");
    if (!f) return NULL;
    size_t cap = 64, cnt = 0;
    int8_t *buf = malloc(cap * 144);
    char line[512];
    int ok = buf != NULL;
    while (ok && fgets(line, sizeof line, f)) {
        size_t len = strlen(line);
        while (len && isspace((unsigned char)line[len - 1])) line[--len] = 0;
        if (!len) continue;
        if (len != 288) ok = 0;
        for (size_t i = 0; ok && i < 288; i++)
            if (!isxdigit((unsigned char)line[i])) ok = 0;
        if (!ok) break;
        if (cnt == cap) {
            cap *= 2;
            int8_t *bigger = realloc(buf, cap * 144);
            if (!bigger) {
                ok = 0;
                break;
            }
            buf = bigger;
        }
        for (int b = 0; b < 144; b++) {
            char pair[3] = {line[2 * (143 - b)], line[2 * (143 - b) + 1], 0};
            buf[cnt * 144 + b] = (int8_t)(uint8_t)strtoul(pair, NULL, 16);
        }
        cnt++;
    }
    fclose(f);
    if (!ok || !cnt) {
        free(buf);
        return NULL;
    }
    *n_words = cnt;
    return buf;
}

#endif
