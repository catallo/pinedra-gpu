// SPDX-License-Identifier: GPL-3.0-only
/* Reads TGSI programs between lines "FRAG" and "END" from stdin; a line "KEY
 * abcd n" sets the swizzle of sampler n, "DOT 1" lets it use the core's dot
 * product, "EARLY 1" fetch texels before the program, "NARROW 1" use a core of level 8, "PACK 1" let varyings share registers (level 9),
 * "FULL n" says which samplers' texels all have alpha 1 (mf_key.full), "NOALPHA 1" that nothing uses the colour's
 * alpha (mf_key.no_alpha),
 * "LINK a b c d e f g h" (hexadecimal) says which components of the varyings are equal (mf_key.link), and "ONES n" says which varyings are 1 (mf_key.ones). Prints each
 * compiled program for test_compiler.py. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "tgsi/tgsi_parse.h"
#include "tgsi/tgsi_text.h"
#include "mf_compile.h"
int main(void)
{
    static char line[4096], text[1 << 20];
    static struct tgsi_token tok[1 << 16];
    size_t n = 0;
    bool on = false;
    struct mf_key key = {0};
    struct mf_vkey vkey = {0}; /* "VKEY pos n", then for each varying its components and where they come from: vertex programs */
    bool vertex = false;
    for (int i = 0; i < 8; i++)
        for (int k = 0; k < 4; k++)
            key.swz[i][k] = k;
    while (fgets(line, sizeof line, stdin)) {
        if (!strncmp(line, "KEY", 3)) {
            const int u = strlen(line) > 9 ? line[9] - '0' : 0;
            for (int k = 0; k < 4; k++)
                key.swz[u & 7][k] = line[4 + k] - '0';
            continue;
        }
        if (!strncmp(line, "DOT", 3)) {
            key.dot = line[4] == '1';
            continue;
        }
        if (!strncmp(line, "EARLY", 5)) {
            key.early = line[6] == '1';
            continue;
        }
        if (!strncmp(line, "LINK", 4)) {
            char *e = line + 4;
            for (int k = 0; k < 8; k++)
                key.link[k] = strtoul(e, &e, 16);
            continue;
        }
        if (!strncmp(line, "PACK", 4)) {
            key.pack = line[5] == '1';
            continue;
        }
        if (!strncmp(line, "NARROW", 6)) {
            key.narrow = line[7] >= '1';
            key.grey = line[7] == '2';
            continue;
        }
        if (!strncmp(line, "FULL", 4)) {
            key.full = atoi(line + 5);
            continue;
        }
        if (!strncmp(line, "NOALPHA", 7)) {
            key.no_alpha = line[8] == '1';
            continue;
        }
        if (!strncmp(line, "ONES", 4)) {
            key.ones = atoi(line + 5);
            continue;
        }
        if (!strncmp(line, "VKEY", 4)) {
            char *e = line + 4;
            vertex = true;
            vkey.pos = strtoul(e, &e, 10);
            vkey.varyings = strtoul(e, &e, 10);
            for (int k = 0; k < vkey.varyings; k++) {
                vkey.comps[k] = strtoul(e, &e, 10);
                for (int x = 0; x < vkey.comps[k]; x++)
                    vkey.from[k][x] = strtoul(e, &e, 10);
            }
            continue;
        }
        if (!strcmp(line, "FRAG\n") || !strcmp(line, "VERT\n")) {
            on = true;
            n = 0;
        }
        if (!on)
            continue;
        n += snprintf(text + n, sizeof text - n, "%s", line);
        char *e = strstr(line, ": END");
        if (!e || (e[5] != '\n' && e[5] != 0))
            continue;
        on = false;
        struct mf_prog p;
        if (!tgsi_text_translate(text, tok, 1 << 16)) {
            printf("bad text\n");
            continue;
        }
        if (!(vertex ? mf_compile_vertex(tok, &key, &vkey, &p) : mf_compile(tok, &key, &p))) {
            printf("error %s\n", p.error);
            continue;
        }
        printf("ok %u %u %u %u %d %d %d", p.n, p.slots, p.regs, p.varyings, p.kill, p.coord, p.face);
        for (unsigned i = 0; i < p.n; i++)
            printf(" %08x%08x%08x", p.code[i][2], p.code[i][1], p.code[i][0]);
        for (unsigned i = 0; i < p.slots; i++)
            for (int k = 0; k < 4; k++) {
                struct mf_scalar *s = &p.slot[i][k];
                if (s->imm)
                    printf(" i%.9g", s->value);
                else
                    printf(" c%u.%u*%.9g", s->index, s->comp, s->value);
            }
        printf(" from");
        for (unsigned k = 0; k < p.varyings; k++)
        {
            printf(" :");
            for (unsigned x = 0; x < p.var[k].comps; x++)
                printf("%u%u", p.var[k].from[x], p.var[k].sel[x]);
        }
        if (p.coord)
            printf(" %u", p.inputs);
        if (p.face)
            printf(" F");
        for (unsigned k = 0; k < 2; k++)
            if (p.early >> 8 * k & 64)
                printf(" E%u", (p.early >> 8 * k & 191) | k << 8);
        if (p.narrow)
            printf(" N");
        struct mf_link l;
        if (vertex)
            printf(" G%d A%d %llx", p.guard, p.affine && !p.weigh, (unsigned long long)p.on);
        else if (mf_links(tok, &l, 1))
            printf(" L%x", l.link);
        printf("\n");
        mf_prog_free(&p);
    }
    return 0;
}
