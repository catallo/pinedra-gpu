/* hud_core.h - The drivers' own overlay (hud_core.c): what it shows, built as quads and a picture,
 * for the GL driver (hud.c) and the ES2 profile's Gallium driver (driver/es2/pinedra/mf_overlay.c),
 * which each draw them their own way. */
#ifndef HUD_CORE_H
#define HUD_CORE_H

#include <stdint.h>
#include "dev.h"

#define HUD_TEX_W 256           /* the font's texture (hud_font_pixels): one byte, its alpha, a texel */
#define HUD_TEX_H 256

/* a corner of a quad: x, y in the window's pixels from its top left (z 0), the texture's u, v, RGBA */
typedef struct { float x, y, z, u, v; uint8_t c[4]; } hud_vtx;

/* what a driver tells the overlay at a swap */
typedef struct hud_in {
    pnd_dev *dev;               /* the core: its frames' clocks and the screen's refreshes; NULL: none */
    int swap_interval;          /* the refreshes a swap waits for (above 1: a fixed lower frame rate) */
    int opaque;                 /* the frame before stays under the overlay: its panels opaque and still */
    /* filled by sample() at each swap while the statistics show, and only then */
    void (*sample)(struct hud_in *in);
    double game_cpu_us;         /* the game thread's CPU time, us; < 0 none */
    double drv_cpu_us;          /* the driver thread's, us; < 0 none */
    double wait_us;             /* the game thread's waits for the driver's thread, the core and the screen, us */
    int wait_mod32;             /* wait_us counts mod 2^32 */
    int game_tid;               /* the game thread's id, for the detailed panel's figures from Linux */
} hud_in;

extern int hud_hold;            /* the start animation plays: not over it (splash.c) */
int pnd_collection_title(void);
int hud_set(int mode);
void hud_notice(const char *fmt, ...);
void hud_warning(const char *fmt, ...);

/* Alt + Print Screen from the core's input ring: at every swap */
void hud_keys(pnd_dev *d);
/* the font's texture, HUD_TEX_W x HUD_TEX_H texels of alpha, with a solid block in a corner */
void hud_font_pixels(uint8_t *px);
/* at a swap: the statistics measured; 1: something to show (then hud_build) */
int hud_begin(hud_in *in);
/* the quads for a window of W x H pixels; their indices' number (0: nothing to draw) */
int hud_build(int w, int h);
/* the quads (two triangles each, by index): the first FONT_N indices with the font's texture, the
 * rest (the graph's one quad) with the graph's picture; the indices' number */
int hud_quads(const hud_vtx **v, const uint16_t **idx, int *font_n);
/* the graph's picture, RGBA, *W x *H, NULL when no quad shows it; *FRESH: drawn anew since the last
 * call (to be handed over again) */
const uint8_t *hud_graph(int *w, int *h, int *fresh);

#endif
