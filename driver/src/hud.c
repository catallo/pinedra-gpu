/* hud.c - The driver's own overlay (hud_core.c, which builds what it shows: the frame rate and
 * where a frame's time goes, and notices of the driver's own) drawn by the GL driver.
 *
 * It is drawn with the driver's own GL functions (gl_rename.h), as the start animation is, in the
 * driver thread's turn at the swap, after the game's last draw and before the frame ends: the
 * state it changes is saved and put back (the attribute groups, the client arrays, the three
 * matrices), and none of it reaches a display list, the program's copy of the state or a render
 * target. Its quads are gathered in an array and drawn with one glDrawElements, the graph as a
 * picture of its own pixels drawn on the CPU and handed over as a texture every frame (the
 * driver keeps such a texture in rows: gl_tex.c), one quad. What costs the core and the CPU here
 * is the triangles: the first version sent about 140 quads vertex by vertex, the graph's line
 * 95 of them, and took about 2 % of an uncapped frame rate; with the CPU's line as a second set
 * of 95 it was 2 to 3 %, gathered in one draw or not. Nothing while nothing is shown (one
 * comparison a swap).
 */
#include <stdatomic.h>
#include <stdlib.h>
#include <time.h>

#include "gl_int.h"
#include "hud_core.h"
#include "thread.h"

#define HUD_TEX 0x7FFE0001u     /* the font's texture: a name no program asks for */
#define GRAPH_TEX 0x7FFE0002u   /* the graph's picture, drawn on the CPU (graph_picture) */

static int gtex_w, gtex_h;      /* the graph's texture's size */

/* the font's texture (hud_font_pixels) */
static int font_texture(void)
{
    gltex *t = tex_get(HUD_TEX, 0);
    if (t && (t->has & 1)) {
        glBindTexture(GL_TEXTURE_2D, HUD_TEX);
        return 1;
    }
    uint8_t *px = malloc(HUD_TEX_W * HUD_TEX_H);
    if (!px)
        return 0;
    hud_font_pixels(px);
    glBindTexture(GL_TEXTURE_2D, HUD_TEX);
    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_ALPHA, HUD_TEX_W, HUD_TEX_H, 0, GL_ALPHA, GL_UNSIGNED_BYTE, px);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    free(px);
    return 1;
}

/* the game's own thread's CPU time, us (-1: none to read). Its CPU clock by its thread id
 * (Linux's per-thread clock ids, made as glibc's pthread_getcpuclockid makes them), from any
 * thread of the process: the driver's thread runs this */
static double game_cpu_us(void)
{
    int game = 0, copy = 0;
    dev_thread_ids(g->dev, &game, &copy);
    if (game <= 0)
        return -1;
    clockid_t c = (clockid_t)((~(unsigned)game << 3) | 6);
    struct timespec ts;
    if (clock_gettime(c, &ts))
        return -1;
    return ts.tv_sec * 1e6 + ts.tv_nsec / 1e3;
}

/* what the overlay is told at a swap, while the statistics show: the game thread's CPU time; the
 * driver thread's; the game thread's waits for it, or without it for the core and the screen,
 * which it waits for itself then */
static void sample(hud_in *in)
{
    int game = 0, copy = 0;
    in->game_cpu_us = game_cpu_us();
    in->drv_cpu_us = pnd_threaded ? thread_cpu_us : -1;
    in->wait_mod32 = pnd_threaded;
    in->wait_us = pnd_threaded ? (double)atomic_load_explicit(&thread_wait_us, memory_order_relaxed) : dev_wait_us + dev_screen_us;
    dev_thread_ids(g->dev, &game, &copy);
    in->game_tid = game;
}

/* at every swap, before the frame ends (gl_draw.c, pnd_gl_swap_now) */
void hud_frame(void)
{
    hud_keys(g->dev);
    if (hud_hold || dev_emulated(g->dev))
        return;
    hud_in in = { .dev = g->dev, .swap_interval = g->swap_interval, .opaque = pv_active(), .sample = sample };
    if (!hud_begin(&in) || !attrib_room())
        return;

    /* the program's window: the viewport below is mapped into its rectangle, as the program's own are
     * (gl_state.c, map_viewport): with half the lines, and with a CRT's visible area (g->sa: a
     * window reduced in the middle of the 640 x 480 framebuffer, unscaled or scaled), whose overlay
     * the framebuffer's size put partly past the rectangle's right and bottom edges, into the part
     * the CRT does not show (0.5.66: the statistics were cut off on 15 kHz CRTs whose visible area was
     * made smaller) */
    int area = g->cfg.half_lines || g->sa[2];
    int w = area ? g->win_w : g->width, h = area ? g->win_h : g->height;
    if (!hud_build(w, h))
        return;
    const hud_vtx *vb;
    const uint16_t *ib;
    int font_n, ni = hud_quads(&vb, &ib, &font_n);

    /* the game's last batch goes out first, as it would at the swap: its cost is not the overlay's */
    flush_draw();
    int lc = g->list_compiling;
    g->list_compiling = 0;
    own_state os = own_begin();         /* drawn at once, in clip coordinates (gl_order.c) */
    double proj[16], mv[16], tm[16];
    glPushAttrib(GL_ALL_ATTRIB_BITS);
    glPushClientAttrib(~0u);
    glActiveTexture(GL_TEXTURE1);
    glDisable(GL_TEXTURE_2D);
    glActiveTexture(GL_TEXTURE0);
    glGetDoublev(GL_PROJECTION_MATRIX, proj);
    glGetDoublev(GL_MODELVIEW_MATRIX, mv);
    glGetDoublev(GL_TEXTURE_MATRIX, tm);
    glMatrixMode(GL_TEXTURE);
    glLoadIdentity();
    glMatrixMode(GL_PROJECTION);
    glLoadIdentity();
    glOrtho(0, w, h, 0, -1, 1);
    glMatrixMode(GL_MODELVIEW);
    glLoadIdentity();
    glViewport(0, 0, w, h);
    glDisable(GL_DEPTH_TEST);
    glDisable(GL_ALPHA_TEST);
    glDisable(GL_STENCIL_TEST);
    glDisable(GL_SCISSOR_TEST);
    glDisable(GL_CULL_FACE);
    glDisable(GL_LIGHTING);
    glDisable(GL_FOG);
    glDisable(GL_TEXTURE_GEN_S);
    glDisable(GL_TEXTURE_GEN_T);
    for (int i = 0; i < MAX_CLIP_PLANES; i++)
        glDisable(GL_CLIP_PLANE0 + i);
    glDepthMask(GL_FALSE);
    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
    glShadeModel(GL_SMOOTH);
    glEnable(GL_BLEND);
    glBlendEquation(GL_FUNC_ADD);
    glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
    glEnable(GL_TEXTURE_2D);
    glTexEnvi(GL_TEXTURE_ENV, GL_TEXTURE_ENV_MODE, GL_MODULATE);

    glClientActiveTexture(GL_TEXTURE1);
    glDisableClientState(GL_TEXTURE_COORD_ARRAY);
    glClientActiveTexture(GL_TEXTURE0);
    glDisableClientState(GL_NORMAL_ARRAY);
    glDisableClientState(GL_FOG_COORDINATE_ARRAY);
    glEnableClientState(GL_VERTEX_ARRAY);
    glEnableClientState(GL_TEXTURE_COORD_ARRAY);
    glEnableClientState(GL_COLOR_ARRAY);
    glVertexPointer(3, GL_FLOAT, sizeof(hud_vtx), &vb[0].x);
    glTexCoordPointer(2, GL_FLOAT, sizeof(hud_vtx), &vb[0].u);
    glColorPointer(4, GL_UNSIGNED_BYTE, sizeof(hud_vtx), vb[0].c);
    if (font_texture())
        glDrawElements(GL_TRIANGLES, font_n, GL_UNSIGNED_SHORT, ib);
    int gw, gh, graph_new;
    const uint8_t *gpx = hud_graph(&gw, &gh, &graph_new);
    if (gpx) {
        /* the picture when it was drawn anew: the whole level by glTexSubImage2D, which the driver
         * keeps in rows of the core's memory (gl_tex.c, rows_upload); defined anew when its size
         * changes */
        glBindTexture(GL_TEXTURE_2D, GRAPH_TEX);
        glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
        if (!graph_new)
            ;
        else if (gtex_w != gw || gtex_h != gh) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, gw, gh, 0, GL_RGBA, GL_UNSIGNED_BYTE, gpx);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
            gtex_w = gw, gtex_h = gh;
        } else
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, gw, gh, GL_RGBA, GL_UNSIGNED_BYTE, gpx);
        glDrawElements(GL_TRIANGLES, ni - font_n, GL_UNSIGNED_SHORT, ib + font_n);
    }

    glMatrixMode(GL_TEXTURE);
    glLoadMatrixd(tm);
    glMatrixMode(GL_PROJECTION);
    glLoadMatrixd(proj);
    glMatrixMode(GL_MODELVIEW);
    glLoadMatrixd(mv);
    glPopClientAttrib();
    glPopAttrib();
    g->list_compiling = lc;
    own_end(os);
}
