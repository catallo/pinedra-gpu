/* osdtest.c - osd.c on the host: the table of PND_OSD_MAP, an option's choice and an action's press,
 * with this file's own words in place of the core's.
 *     cc -std=gnu11 -Wall -Wextra -pthread -o osdtest tools/osdtest.c src/osd.c && ./osdtest */
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>

int pnd_gl_osd_value(const char *name);
int pnd_gl_osd_pressed(const char *name);

static uint64_t word[2];
static int core;

int pnd_osd_word(int which, uint64_t *w)
{
    if (!core)
        return 0;
    *w = word[which];
    return 1;
}

static int checks, errors;
static void chk(int ok, const char *what)
{
    checks++;
    if (!ok) {
        errors++;
        printf("ERROR: %s\n", what);
    }
}

int main(void)
{
    /* the last part is no line (a bit below 25): the table ends before it */
    setenv("PND_OSD_MAP", "detail:25:2:3,refresh:27:1:2,coin:28:0:0,lives:30:4:9,far:62:1:2,test:61:0:0,bad:3:1:2,after:40:1:2", 1);
    setenv("PND_OSD_PULSED", "0x0000000010000000", 1);        /* coin's bit was 1 when the lines were put */
    setenv("PND_OSD_DETAIL", "2", 1);
    setenv("PND_OSD_LIVES", "12", 1);

    /* no core yet: the start's choices */
    chk(pnd_gl_osd_value("detail") == 2, "before the core: PND_OSD_DETAIL");
    chk(pnd_gl_osd_value("refresh") == 0, "before the core: an option without its variable is 0");
    chk(pnd_gl_osd_value("lives") == 0, "before the core: a variable past the choices is 0");
    chk(pnd_gl_osd_pressed("coin") == 0, "before the core: nothing pressed");
    chk(pnd_gl_osd_value("nobody") == -1 && pnd_gl_osd_pressed("nobody") == -1, "a name not in the table");
    chk(pnd_gl_osd_value("coin") == -1, "an action has no value");
    chk(pnd_gl_osd_pressed("detail") == -1, "an option is not pressed");
    chk(pnd_gl_osd_value("bad") == -1 && pnd_gl_osd_value("after") == -1, "the table ends at a part that is no line");
    chk(pnd_gl_osd_value(NULL) == -1, "no name");

    core = 1;
    word[0] = 1ull << 25 | 1ull << 27 | 8ull << 30 | 1ull << 62 | 0x1FFFFFF;     /* the core's own bits below 25 all set */
    word[1] = 1ull << 28;
    chk(pnd_gl_osd_value("detail") == 1 && pnd_gl_osd_value("DETAIL") == 1, "an option's choice, the name in any case");
    chk(pnd_gl_osd_value("refresh") == 1, "one bit");
    chk(pnd_gl_osd_value("lives") == 8, "four bits");
    chk(pnd_gl_osd_value("far") == 1, "bit 62");
    word[0] = 3ull << 25 | 9ull << 30;
    chk(pnd_gl_osd_value("detail") == 0 && pnd_gl_osd_value("lives") == 0, "a number past the choices counts as the first");
    chk(pnd_gl_osd_pressed("coin") == 0, "the bit as it was when the lines were put: not pressed");
    word[1] ^= 1ull << 28;
    chk(pnd_gl_osd_pressed("coin") == 1, "the bit flipped: pressed");
    chk(pnd_gl_osd_pressed("coin") == 0, "once");
    word[1] ^= 1ull << 28 | 1ull << 61;
    chk(pnd_gl_osd_pressed("test") == 1 && pnd_gl_osd_pressed("coin") == 1, "two actions, each its own bit");
    chk(pnd_gl_osd_pressed("test") == 0 && pnd_gl_osd_pressed("coin") == 0, "and each once");

    printf("osdtest: %d checks, %d errors\n%s\n", checks, errors, errors ? "FAILED" : "PASS");
    return errors != 0;
}
