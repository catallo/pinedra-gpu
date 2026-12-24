/* es2devtest.c - the device layer opened for the ES2 profile's core (dev_open_es2), emulated: its level, its
 * window, and the packets' lengths at the end of the ring. The profile's SET_DEPTH (opcode 8, two words) must not
 * be cut at the ring's end; the GL core's lengths stay as they were, where opcode 8 is a NOP's. Then each packet of the
 * profile, with every number of words left before the end from 1 to 12. Prints what it checks; status 0 when all of
 * it holds. */
#include <stdio.h>
#include <string.h>
#include "../src/dev.h"

static int bad;

static void check(int ok, const char *what)
{
    printf("es2devtest: %s: %s\n", what, ok ? "ok" : "WRONG");
    bad |= !ok;
}

/* submits NOPs up to one word before the end of the ring, then a packet of opcode 8; returns the ring */
static volatile uint32_t *fill(pnd_dev *d)
{
    static uint32_t nops[PND_RING_WORDS];
    memset(nops, 0, sizeof nops);
    dev_submit(d, nops, PND_RING_WORDS - 1);
    const uint32_t depth[2] = { 8u << 24, 0x34000000u };
    dev_submit(d, depth, 2);
    return dev_ptr(d, PND_RING);
}

/* each packet with 1 to 12 words left in the ring: whole before the end, or NOPs to there and whole at the start. Its
 * words look like addresses, whose upper bytes are opcodes too, and a small number, as in a VERTS */
static int whole_packets(pnd_dev *d)
{
    static const unsigned len[11] = { 1, 2, 4, 1, 1, 3, 9, 4, 2, 3, 7 };    /* doc/SPEC_ES2.md */
    static uint32_t nops[PND_RING_WORDS];
    volatile uint32_t *r = dev_ptr(d, PND_RING);
    uint32_t tail = 0;
    int good = 1;
    for (unsigned op = 1; op <= 10; op++)
        for (unsigned room = 1; room <= 12; room++) {
            const unsigned n = len[op];
            uint32_t w[9] = { op << 24 };
            for (unsigned i = 1; i < n; i++)
                w[i] = i == 2 ? 0x542B : 0x30000000u + (i << 24) + (room << 8);
            const uint32_t gap = (PND_RING_WORDS - room - tail) & (PND_RING_WORDS - 1);
            dev_submit(d, nops, gap);
            for (unsigned i = 0; i < 12; i++)
                r[PND_RING_WORDS - 1 - i] = r[i] = 0xEEEEEEEEu;
            dev_submit(d, w, n);
            uint32_t at = n <= room ? PND_RING_WORDS - room : 0;
            int ok = 1;
            for (unsigned i = 0; at == 0 && i < room; i++)
                ok &= r[PND_RING_WORDS - room + i] == 0;
            for (unsigned i = 0; i < n; i++)
                ok &= r[at + i] == w[i];
            if (!ok)
                printf("es2devtest: opcode %u, %u words, is cut with %u left\n", op, n, room);
            good &= ok;
            /* where the next one begins, as the driver has it: at the start again */
            tail = (at + n) & (PND_RING_WORDS - 1);
            if (!ok)
                return 0;
        }
    return good;
}

int main(void)
{
    pnd_dev *e = dev_open_es2(1);
    check(e != NULL, "dev_open_es2 opens the emulated device");
    if (!e)
        return 1;
    check(dev_es2_level(e) == 0xFFFF, "its level is the newest");
    check(dev_core_version(e) == 0xFFFF, "its version as the GL core's when emulated");
    check(dev_window_wc(e) == dev_ptr(e, PND_WINDOW), "its window is the emulated one");
    volatile uint32_t *r = fill(e);
    check(r[PND_RING_WORDS - 1] == 0 && r[0] == 8u << 24 && r[1] == 0x34000000u,
          "SET_DEPTH goes whole to the ring's start, a NOP before the end");
    dev_close(e);
    e = dev_open_es2(1);
    check(whole_packets(e), "each packet goes whole to the ring, before its end or at its start");
    dev_close(e);

    pnd_dev *g = dev_open(1, 0);
    check(dev_es2_level(g) == 0, "dev_open: level 0, the GL core");
    r = fill(g);
    check(r[PND_RING_WORDS - 1] == 8u << 24 && r[0] == 0x34000000u, "dev_open: opcode 8 is one word, as before");
    dev_close(g);
    printf("es2devtest: %s\n", bad ? "FAILED" : "ok");
    return bad;
}
