/* sdlringtest.c - The input ring as the runtime's SDL2 reads it (doc/CORE.md section 6), against a stand-in
 * for the core that writes it as rtl/core/input_bridge.sv does: event i's entry, then the count i + 1, and the
 * count for the first time with the first event. Until then the count's word is what lay in memory: the last
 * core's, or after power-on anything. Whatever it is, the pad's and the keyboard's first event has to arrive.
 *
 * SDL_pinedrainput.c is the file of ports/runtime/sdl2-2.30.9-pinedra.patch, taken from there by
 * sdlringtest.sh without its SDL headers; the names it needs from them are below. */
#include <dlfcn.h>
#include <fcntl.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/mman.h>
#include <unistd.h>

#define SDL_VIDEO_DRIVER_DUMMY 1
#ifndef __LINUX__
#define __LINUX__ 1
#endif
typedef uint32_t Uint32;
typedef int32_t Sint32;
typedef uint8_t Uint8;
typedef int8_t Sint8;
typedef int16_t Sint16;
typedef uint16_t Uint16;
typedef enum { SDL_FALSE, SDL_TRUE } SDL_bool;
typedef struct SDL_Window SDL_Window;
typedef int SDL_Keymod;
enum { SDL_RELEASED, SDL_PRESSED, SDL_MOUSEWHEEL_NORMAL = 0, SDL_BUTTON_LEFT = 1, SDL_BUTTON_MIDDLE, SDL_BUTTON_RIGHT };
#define SDL_zero(x) memset(&(x), 0, sizeof(x))
#define SDL_arraysize(a) (sizeof(a) / sizeof((a)[0]))
#define SDL_fabsf fabsf
#define SDL_atof atof
#define SDL_getenv getenv
#define SDL_strlen strlen
#define SDL_strchr strchr
#define SDL_memcpy memcpy
#define SDL_strcasecmp strcasecmp
#define SDL_strncasecmp strncasecmp
#define KMOD_SHIFT 0x3
#define KMOD_CTRL 0xC0
#define KMOD_LALT 0x100
#define KMOD_ALT 0x300
#define KMOD_GUI 0xC00
#define KMOD_CAPS 0x2000
typedef enum {
    SDL_SCANCODE_UNKNOWN,
#include "scancodes.h"          /* every other name the file has, made by sdlringtest.sh */
} SDL_Scancode;

/* what the file sends SDL: the keys are counted, the rest is nothing here */
static int keys_down;
static int SDL_SendKeyboardKey(Uint8 state, SDL_Scancode sc)
{
    keys_down += state == SDL_PRESSED && sc == SDL_SCANCODE_A;
    return 1;
}
static int SDL_SendKeyboardText(const char *t) { (void)t; return 1; }
static int SDL_SendMouseMotion(SDL_Window *w, int id, int rel, int x, int y)
{
    (void)w, (void)id, (void)rel, (void)x, (void)y;
    return 1;
}
static int SDL_SendMouseButton(SDL_Window *w, int id, Uint8 s, Uint8 b)
{
    (void)w, (void)id, (void)s, (void)b;
    return 1;
}
static int SDL_SendMouseWheel(SDL_Window *w, int id, float x, float y, int d)
{
    (void)w, (void)id, (void)x, (void)y, (void)d;
    return 1;
}
static SDL_Keymod SDL_GetModState(void) { return 0; }
static SDL_Scancode SDL_GetScancodeFromName(const char *n) { (void)n; return SDL_SCANCODE_UNKNOWN; }
static Uint32 SDL_GetTicks(void) { return 0; }

/* /dev/mem: the control block is an array here */
static Uint32 block[0x3000 / 4];
static int mem_open(const char *path, int flags) { (void)path, (void)flags; return 3; }
static int mem_close(int fd) { (void)fd; return 0; }
static void *mem_map(void *a, size_t n, int prot, int flags, int fd, unsigned long at)
{
    (void)a, (void)n, (void)prot, (void)flags, (void)fd, (void)at;
    return block;
}
static int mem_unmap(void *p, size_t n) { (void)p, (void)n; return 0; }
#define open mem_open
#define close mem_close
#define mmap mem_map
#define munmap mem_unmap
#include "SDL_pinedrainput.c"
#undef open
#undef close
#undef mmap
#undef munmap

/* the core: its count of events since it was loaded, and an event */
static Uint32 core_n;
static void event(int type, Uint32 payload)
{
    volatile Uint32 *e = block + 0x2800 / 4 + 2 * (core_n & 255);
    e[0] = payload;
    e[1] = (core_n & 0xFFFF) << 16 | (Uint32)type << 12;
    core_n++;
    block[0x2000 / 4] = core_n;
}

#define PRESSES 300                     /* more than the ring holds */

/* a program's start with COUNT in the count's word, the core at event N: a press and a release of the pad's A
 * and of the key A, the ring read after each as SDL_PumpEvents does. All of them have to arrive */
static int start(const char *what, Uint32 count, Uint32 n)
{
    int pads = 0, first = 0;
    PND_InputClose();
    memset(block + 0x2800 / 4, 0xA5, 256 * 8);
    block[0x10 / 4] = 0x52444E50;
    block[0x14 / 4] = 22;
    block[0x2000 / 4] = count;
    core_n = n;
    keys_down = 0;
    if (!PND_InputOpen()) {
        printf("FAILED: no input\n");
        return 1;
    }
    PND_InputPoll();
    for (int i = 1; i <= PRESSES; i++) {
        event(3, 0x10);
        PND_InputPoll();
        if (PND_InputPad()->buttons == 0x10) {
            pads++;
            if (!first)
                first = i;
        }
        event(3, 0);
        PND_InputPoll();
        event(1, 0x200 | 0x1C);
        PND_InputPoll();
        event(1, 0x1C);
        PND_InputPoll();
    }
    if (pads == PRESSES && keys_down == PRESSES)
        return 0;
    printf("FAILED: %s, count 0x%08x: %d of %d presses of the pad arrive (the first is number %d), %d of the key\n",
           what, count, pads, PRESSES, first, keys_down);
    return 1;
}

int main(void)
{
    /* (not 1: the core's first event writes the same count, and only the second shows) */
    static const Uint32 left[] = { 0, 2, 5, 300, 0x12345678, 0x7FFFFFFF, 0x80000000, 0x80000001, 0x80000002, 0xA5A5A5A5,
                                   0xC0000000, 0xFFFFFEFF, 0xFFFFFFFF };
    static const Uint32 on[] = { 1, 5, 300, 0x7FFFFF00 };
    int bad = 0;
    PND_input_window = (SDL_Window *)block;
    for (unsigned i = 0; i < SDL_arraysize(left); i++)
        bad += start("a core just loaded", left[i], 0);
    for (unsigned i = 0; i < SDL_arraysize(on); i++)
        bad += start("a core with events before", on[i], on[i]);
    printf("sdlringtest: %d starts, %d failed\n", (int)(SDL_arraysize(left) + SDL_arraysize(on)), bad);
    return bad != 0;
}
