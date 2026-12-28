/* osdlosttest.c - what a game's OSD lines say once the core is gone (another core loaded): dev.c's own
 * core_gone_now and dev_osd_word with osd.c, on memory of this program's in place of the core's.
 *     cc -std=gnu11 -pthread -o osdlosttest tools/osdlosttest.c src/osd.c && ./osdlosttest */
#include "../src/dev.c"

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

static void asked_to_end(int s) { (void)s; }

int main(int argc, char **argv)
{
    int unread = argc > 1;                      /* the core goes before the game's first look */
    setenv("PND_OSD_MAP", "detail:25:2:3,coin:28:0:0", 1);
    setenv("PND_OSD_PULSED", "0", 1);
    setenv("PND_OSD_DETAIL", "1", 1);
    setenv("PND_LEAVE_MS", "60000", 1);
    unsetenv("PND_GONE_NOTE");
    signal(SIGTERM, asked_to_end);
    core.mem = core.wc = mmap(NULL, PND_WINDOW_SIZE, PROT_READ | PROT_WRITE,
                              MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (core.mem == MAP_FAILED)
        return 1;
    put(0, 2ull << 25);
    put(1, 1ull << 28);
    if (!unread) {
        chk(pnd_gl_osd_value("detail") == 2, "the player's choice");
        chk(pnd_gl_osd_pressed("coin") == 1 && pnd_gl_osd_pressed("coin") == 0, "pressed once");
    }
    core_gone_now(&core, "test");
    chk(*reg32(&core, PND_CTRL + 0x2010) == 0, "the core's memory is taken away");
    chk(pnd_gl_osd_value("detail") == (unread ? 1 : 2), unread ? "never read: the start's choice" : "the choice stays");
    chk(pnd_gl_osd_pressed("coin") == 0, "no press that nobody made");
    printf("osdlosttest%s: %s\n", unread ? " (never read)" : "", errors ? "FAILED" : "PASS");
    fflush(stdout);
    if (unread || errors)
        _exit(errors != 0);
    execl("/proc/self/exe", argv[0], "unread", (char *)NULL);
    return 1;
}
