/* osd.c - a game's own lines in MiSTer's OSD, read while the game runs.
 *
 * A game names its lines in a file (an option with its choices, an action; the SDK's
 * docs/08-shipping.md, "The game's own lines in the OSD"). What starts the game (the SDK's launcher,
 * Pinedra Collection's daemon, or the game's own script) puts them into the core's menu with
 * pinedra_osd.py and passes on what that prints:
 *
 *     PND_OSD_<NAME>=n     an option's choice at the start, counted from 0
 *     PND_OSD_MAP=...      name:bit:bits:choices of every option and name:bit:0:0 of every action,
 *                          with commas between them: where each line stands in the core's option word
 *     PND_OSD_PULSED=0x..  the word of the pulsed lines as it was then
 *
 * The core passes the OSD's option word on at the control block's 0x2010 and flips a bit of 0x2018
 * each time a line is chosen (doc/CORE.md section 6). The two calls below look a line up by its name:
 *
 *     int pnd_gl_osd_value(const char *name);      an option's choice now, counted from 0
 *     int pnd_gl_osd_pressed(const char *name);    1 when an action was chosen since the call before
 *
 * Nothing of the GL state. One thread at a time. */
#include <ctype.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#include "osd.h"

#define OSD_MAX 38                      /* the option word's bits 25 to 62 are a game's */

struct osd_line {
    char name[32];
    unsigned char bit, bits, choices;   /* bits 0: an action */
    unsigned char seen;                 /* an action's bit of the pulsed word as taken last */
};

static struct osd_line lines[OSD_MAX];
static int count;
static pthread_once_t once = PTHREAD_ONCE_INIT;

/* PND_OSD_MAP into the table; a part that is not name:bit:bits:choices ends it (the parts before stay) */
static void read_map(void)
{
    const char *s = getenv("PND_OSD_MAP"), *p = getenv("PND_OSD_PULSED");
    unsigned long long pulsed = p ? strtoull(p, NULL, 0) : 0;

    while (s && *s && count < OSD_MAX) {
        struct osd_line *l = &lines[count];
        const char *c = strchr(s, ':');
        unsigned bit, bits, choices;
        int used = 0;

        if (!c || c == s || (size_t)(c - s) >= sizeof l->name)
            break;
        if (sscanf(c, ":%u:%u:%u%n", &bit, &bits, &choices, &used) != 3 || bit < 25 || bits > 38
            || bit + (bits ? bits : 1) > 63 || choices > 255 || (c[used] && c[used] != ','))
            break;
        memcpy(l->name, s, (size_t)(c - s));
        l->name[c - s] = 0;
        l->bit = (unsigned char)bit;
        l->bits = (unsigned char)bits;
        l->choices = (unsigned char)choices;
        l->seen = (unsigned char)(pulsed >> bit & 1);
        count++;
        s = c + used;
        if (*s == ',')
            s++;
    }
}

static struct osd_line *find(const char *name)
{
    pthread_once(&once, read_map);
    for (int i = 0; name && i < count; i++)
        if (!strcasecmp(lines[i].name, name))
            return &lines[i];
    return NULL;
}

/* An option's choice as the OSD has it now, counted from 0 (the first of its file's line). Without a
 * core's word (before pnd_gl_open, on the host) the choice the start passed on in PND_OSD_<NAME>.
 * -1: no option of that name (no lines were put: an older core, a start without them). A number past
 * the choices, left by a file that had more of them, counts as the first */
int pnd_gl_osd_value(const char *name)
{
    struct osd_line *l = find(name);
    uint64_t w;

    if (!l || !l->bits)
        return -1;
    if (pnd_osd_word(0, &w)) {
        unsigned v = (unsigned)(w >> l->bit & ((1ull << l->bits) - 1));
        return v < l->choices ? (int)v : 0;
    }
    char env[48] = "PND_OSD_";
    size_t n = strlen(env);
    for (const char *c = l->name; *c && n < sizeof env - 1; c++)
        env[n++] = (char)toupper((unsigned char)*c);
    env[n] = 0;
    const char *v = getenv(env);
    int i = v ? atoi(v) : 0;
    return i >= 0 && i < l->choices ? i : 0;
}

/* 1 when the player chose an action in the OSD since the call before (the first call: since the
 * game's lines were put), else 0. -1: no action of that name. Ask about once a frame: two choices
 * between two calls would look like none, which a player's hands do not manage */
int pnd_gl_osd_pressed(const char *name)
{
    struct osd_line *l = find(name);
    uint64_t w;

    if (!l || l->bits)
        return -1;
    if (!pnd_osd_word(1, &w))
        return 0;
    unsigned char b = (unsigned char)(w >> l->bit & 1);
    if (b == l->seen)
        return 0;
    l->seen = b;
    return 1;
}
