/* osdlosttest.c - what a game's OSD lines say once the core is gone (another core loaded): dev.c's own
 * core_gone_now and dev_osd_word with osd.c, on memory of this program's in place of the core's.
 *     cc -std=gnu11 -pthread -o osdlosttest tools/osdlosttest.c src/osd.c && ./osdlosttest */
#include "../src/dev.c"
#include <sys/wait.h>

int pnd_gl_osd_value(const char *name);
int pnd_gl_osd_pressed(const char *name);

static pnd_dev core;

int pnd_osd_word(int which, uint64_t *w)
{
    return dev_osd_word(&core, which, w);
}

static int errors;
static void chk(int ok, const char *what)
{
    if (!ok) {
        errors++;
        printf("ERROR: %s\n", what);
    }
}

static void put(int which, uint64_t w)
{
    volatile uint32_t *p = reg32(&core, PND_CTRL + (which ? 0x2018 : 0x2010));
    p[0] = (uint32_t)w;
    p[1] = (uint32_t)(w >> 32);
}

static void count(uint32_t c) { *reg32(&core, PND_CTRL + 0x2008) = c; }

static void asked_to_end(int s) { (void)s; }

/* 0: the memory is taken away. 1: before the game's first look. 2: the core is loaded again, and the
 * game looks before its loss is noticed */
static int run(int way)
{
    static const char *const name[3] = { "the core is gone", "gone before the first look", "loaded again" };
    core.mem = core.wc = mmap(NULL, PND_WINDOW_SIZE, PROT_READ | PROT_WRITE,
                              MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (core.mem == MAP_FAILED)
        return 1;
    core.version = 22;
    count(2353);
    put(0, 1ull << 25);
    put(1, 0);
    if (way != 1) {
        chk(pnd_gl_osd_value("detail") == 1 && pnd_gl_osd_pressed("coin") == 0, "the start");
        put(0, 2ull << 25);                     /* the player picks another choice, and coin */
        put(1, 1ull << 28);
        chk(pnd_gl_osd_value("detail") == 1 && pnd_gl_osd_pressed("coin") == 0, "not before the count goes on");
        count(2354);
        chk(pnd_gl_osd_value("detail") == 2, "the player's choice, a refresh later");
        chk(pnd_gl_osd_pressed("coin") == 1 && pnd_gl_osd_pressed("coin") == 0, "pressed once");
        put(1, 0);                              /* coin again, while the screen the count follows changes */
        chk(pnd_gl_osd_pressed("coin") == 0, "seen, not taken");
        count(1u << 16 | 2355);
        chk(pnd_gl_osd_pressed("coin") == 0, "another screen's count: from there");
        count(1u << 16 | 2356);
        chk(pnd_gl_osd_pressed("coin") == 1, "and taken");
        put(1, 1ull << 28);
        pnd_gl_osd_pressed("coin");
        count(1u << 16 | 2357);
        chk(pnd_gl_osd_pressed("coin") == 1, "a third time");
    }
    if (way == 2) {
        put(0, 0);                              /* the new core's words, its count still the old one's */
        put(1, 0);
        for (int i = 0; i < 3; i++)
            chk(pnd_gl_osd_value("detail") == 2 && pnd_gl_osd_pressed("coin") == 0, "the new core's words are not taken");
        chk(!dev_core_gone(), "the loss is not noticed yet");
        count(1u << 16 | 1);
        chk(pnd_gl_osd_value("detail") == 2 && dev_core_gone(), "the count's jump is noticed by the call");
        for (int i = 2; i < 5; i++) {
            count(1u << 16 | i);
            chk(pnd_gl_osd_value("detail") == 2 && pnd_gl_osd_pressed("coin") == 0, "nor later");
        }
    } else
        core_gone_now(&core, "test");
    chk(*reg32(&core, PND_CTRL + 0x2010) == 0, "the core's memory is taken away");
    chk(pnd_gl_osd_value("detail") == (way == 1 ? 1 : 2), way == 1 ? "never read: the start's choice" : "the choice stays");
    chk(pnd_gl_osd_pressed("coin") == 0, "no press that nobody made");
    printf("osdlosttest, %s: %s\n", name[way], errors ? "FAILED" : "PASS");
    fflush(stdout);
    return errors != 0;
}

int main(void)
{
    int bad = 0;
    setenv("PND_OSD_MAP", "detail:25:2:3,coin:28:0:0", 1);
    setenv("PND_OSD_PULSED", "0", 1);
    setenv("PND_OSD_DETAIL", "1", 1);
    setenv("PND_LEAVE_MS", "60000", 1);
    unsetenv("PND_GONE_NOTE");
    signal(SIGTERM, asked_to_end);
    for (int way = 0; way < 3; way++) {         /* a process each: a core is lost once */
        pid_t p = fork();
        int st = 1;
        if (p == 0)
            _exit(run(way));
        if (p < 0 || waitpid(p, &st, 0) < 0 || st)
            bad = 1;
    }
    return bad;
}
