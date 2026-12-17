/* Runs recorded rings. A file is: memory size, number of words, the words, the memory. replay [-n TIMES] [-fuzz SEEDS] FILE...
   -fuzz also runs each file with a few words and bytes changed, to look for crashes. */
#include "pnd_es2.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
static uint32_t rnd(uint32_t *s)
{
    *s ^= *s << 13;
    *s ^= *s >> 17;
    *s ^= *s << 5;
    return *s;
}
int main(int c, char **v)
{
    int times = 1, fuzz = 0, errors = 0;
    double sec = 0;
    unsigned long long quads = 0, ins = 0, frames = 0;
    for (int i = 1; i < c; i++) {
        if (!strcmp(v[i], "-n")) {
            times = atoi(v[++i]);
            continue;
        }
        if (!strcmp(v[i], "-fuzz")) {
            fuzz = atoi(v[++i]);
            continue;
        }
        FILE *f = fopen(v[i], "rb");
        uint32_t h[2];
        if (!f || fread(h, 4, 2, f) != 2)
            return 1;
        uint32_t *w = malloc(h[1] * 4 + 4), *w2 = malloc(h[1] * 4 + 4);
        uint8_t *m = malloc(h[0]), *m2 = malloc(h[0]);
        if (fread(w, 4, h[1], f) != h[1] || fread(m, 1, h[0], f) != h[0])
            return 1;
        fclose(f);
        for (int k = 0; k < times + fuzz; k++) {
            uint32_t s = 0x9E3779B9u * (k + 1) ^ i;
            memcpy(w2, w, h[1] * 4);
            memcpy(m2, m, h[0]);
            if (k >= times)
                for (int q = 0; q < 6; q++) {
                    w2[rnd(&s) % h[1]] ^= 1u << rnd(&s) % 32;
                    uint32_t a = rnd(&s) % h[0];
                    m2[q & 1 ? a : a & 0x2FFFF] = rnd(&s);
                    m2[0x200000 + rnd(&s) % 0x800] ^= 1 << rnd(&s) % 8;
                }
            struct pnd_es2 *g = pnd_es2_new(m2, h[0]);
            struct timespec a, b;
            clock_gettime(CLOCK_MONOTONIC, &a);
            errors += !!pnd_es2_run(g, w2, h[1]);
            clock_gettime(CLOCK_MONOTONIC, &b);
            if (k < times) {
                const struct pnd_es2_stats *t = pnd_es2_get_stats(g);
                sec += b.tv_sec - a.tv_sec + (b.tv_nsec - a.tv_nsec) / 1e9;
                quads += t->quads;
                ins += t->instructions;
                frames += t->frames;
            }
            pnd_es2_free(g);
        }
        free(w);
        free(w2);
        free(m);
        free(m2);
    }
    printf("%llu frames, %llu quads, %llu instructions in %.3f s: %.1f ns a quad; %d runs with errors\n", frames, quads,
           ins, sec, quads ? sec * 1e9 / quads : 0, errors);
}
