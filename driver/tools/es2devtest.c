/* es2devtest.c - the device layer opened for the ES2 profile's core (dev_open_es2), emulated: its level, its
 * window, and the packets' lengths at the end of the ring. The profile's SET_DEPTH (opcode 8, two words) must not
 * be cut at the ring's end; the GL core's lengths stay as they were, where opcode 8 is a NOP's. Prints what it
 * checks; status 0 when all of it holds. */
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

    pnd_dev *g = dev_open(1, 0);
    check(dev_es2_level(g) == 0, "dev_open: level 0, the GL core");
    r = fill(g);
    check(r[PND_RING_WORDS - 1] == 8u << 24 && r[0] == 0x34000000u, "dev_open: opcode 8 is one word, as before");
    dev_close(g);
    printf("es2devtest: %s\n", bad ? "FAILED" : "ok");
    return bad;
}
