/* refreshdemo.c - The refresh calls (src/refresh.c) on the device: a program on SDL2 that paces its frames in
 * one of three ways, turns its picture at every mouse move (for tools/inputlag.c beside it), and at the end says
 * how long its frames took from reading the input to the screen, by pnd_gl_frame_info.
 *
 *     refreshdemo timer|vsync|USEC [SECONDS] [CPU_MS] [LAYERS]
 *
 * timer: a frame every 16.667 ms by the clock, no vertical sync; vsync: SDL's swap interval 1; a number: the
 * input read USEC before each refresh (pnd_gl_wait_before_refresh). CPU_MS: the program's own work a frame,
 * LAYERS: full-screen blended layers (the core's work). REFRESHDEMO_CHECK=1: the times of pnd_gl_refresh_info
 * against a thread that reads the core's count every 20 us itself. REFRESHDEMO_NOFRAMES=1: no pnd_gl_frame_info,
 * for the watching thread's cost without it. REFRESHDEMO_ES=1: on the ES2 core, OpenGL ES 1.1 and the pnd_es2_
 * names of the calls. No OpenGL library is linked: SDL loads the core's.
 */
#define _GNU_SOURCE
#include <SDL.h>
#include <SDL_opengl.h>
#undef GLAPIENTRY
#include <dirent.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include "../../sdk/include/pinedra.h"

static int (*info)(uint64_t *, uint32_t *, uint64_t *);
static int (*finfo)(uint32_t, pnd_gl_frame_times *);
static int (*waitfor)(uint32_t);

/* what both libraries have: fixed functions with arrays */
#define GLF(X) \
    X(void, ClearColor, (float, float, float, float)) X(void, Clear, (unsigned)) X(void, Enable, (unsigned)) \
    X(void, Disable, (unsigned)) X(void, BlendFunc, (unsigned, unsigned)) X(void, MatrixMode, (unsigned)) \
    X(void, LoadMatrixf, (const float *)) X(void, EnableClientState, (unsigned)) \
    X(void, VertexPointer, (int, unsigned, int, const void *)) X(void, ColorPointer, (int, unsigned, int, const void *)) \
    X(void, DrawArrays, (unsigned, int, int))
#define X(R, N, A) static R (*p##N) A;
GLF(X)
#undef X

static float vx[12000][2];
static unsigned char vc[12000][4];
static int nv;

static void quad(float x, float y, float w, float h, int r, int g, int b, int a)
{
    const float q[6][2] = { { x, y }, { x + w, y }, { x + w, y + h }, { x, y }, { x + w, y + h }, { x, y + h } };
    for (int i = 0; i < 6; i++, nv++) {
        vx[nv][0] = q[i][0], vx[nv][1] = q[i][1];
        vc[nv][0] = (unsigned char)r, vc[nv][1] = (unsigned char)g, vc[nv][2] = (unsigned char)b, vc[nv][3] = (unsigned char)a;
    }
}

static int64_t now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

static void until(int64_t ns)
{
    struct timespec t = { (time_t)(ns / 1000000000), (long)(ns % 1000000000) };
    clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &t, NULL);
}

static int cmp(const void *a, const void *b)
{
    double d = *(const double *)a - *(const double *)b;
    return d < 0 ? -1 : d > 0;
}

static void say(const char *what, double *v, int n)
{
    if (!n) {
        printf("%-26s none\n", what);
        return;
    }
    double s = 0;
    for (int i = 0; i < n; i++)
        s += v[i];
    qsort(v, (size_t)n, sizeof *v, cmp);
    printf("%-26s mean %6.2f  median %6.2f  5%% %6.2f  95%% %6.2f  most %6.2f ms (%d)\n", what, s / n, v[n / 2],
           v[n / 20], v[n - 1 - n / 20], v[n - 1], n);
}

static volatile int stop;
static double errs[8192], abserrs[8192];
static int nerr;

static void *check(void *arg)
{
    (void)arg;
    int fd = open("/dev/mem", O_RDONLY | O_SYNC);
    volatile uint32_t *c = mmap(NULL, 0x3000, PROT_READ, MAP_SHARED, fd, 0x31000000);
    struct sched_param sp = { 20 };
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(1, &set);
    pthread_setaffinity_np(pthread_self(), sizeof set, &set);
    pthread_setschedparam(pthread_self(), SCHED_FIFO, &sp);
    if (c == MAP_FAILED)
        return NULL;
    uint32_t last = c[0x2008 / 4];
    int64_t before = now();
    while (!stop) {
        int64_t b = now();
        uint32_t w = c[0x2008 / 4];
        int64_t a = now();
        if ((w ^ last) & 0xFFFF) {
            uint64_t t;
            uint32_t p;
            if (a - before < 60000 && nerr < 8192 && info(&t, &p, NULL)) {
                double e = (double)((before + a) / 2 - (int64_t)t);
                e -= round(e / p) * p;
                errs[nerr] = e / 1e6, abserrs[nerr++] = fabs(e) / 1e6;
            }
            last = w;
        }
        before = b;
        until(a + 20000);
    }
    return NULL;
}

/* a thread's CPU time, ms */
static double cpu_of(const char *name)
{
    DIR *d = opendir("/proc/self/task");
    struct dirent *e;
    double ms = 0;
    while (d && (e = readdir(d))) {
        char p[300], b[64] = "";
        unsigned long long ns = 0;
        snprintf(p, sizeof p, "/proc/self/task/%s/comm", e->d_name);
        FILE *f = fopen(p, "r");
        if (!f)
            continue;
        if (!fgets(b, sizeof b, f))
            b[0] = 0;
        fclose(f);
        b[strcspn(b, "\n")] = 0;
        if (strcmp(b, name))
            continue;
        snprintf(p, sizeof p, "/proc/self/task/%s/schedstat", e->d_name);
        if ((f = fopen(p, "r"))) {
            if (fscanf(f, "%llu", &ns) == 1)
                ms = ns / 1e6;
            fclose(f);
        }
    }
    if (d)
        closedir(d);
    return ms;
}

#define MAXF 65536
static int64_t rd[MAXF];
static double lag[MAXF], spare[MAXF], drawn[MAXF], pace[MAXF];

int main(int argc, char **argv)
{
    const char *mode = argc > 1 ? argv[1] : "timer";
    double secs = argc > 2 ? atof(argv[2]) : 10, work = argc > 3 ? atof(argv[3]) : 4;
    int layers = argc > 4 ? atoi(argv[4]) : 6, usec = atoi(mode);
    int es = getenv("REFRESHDEMO_ES") != NULL;
    SDL_Init(SDL_INIT_VIDEO);
    if (es) {
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_PROFILE_MASK, SDL_GL_CONTEXT_PROFILE_ES);
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_MAJOR_VERSION, 1);
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_MINOR_VERSION, 1);
    }
    SDL_Window *win = SDL_CreateWindow("refreshdemo", 0, 0, 640, 480, SDL_WINDOW_OPENGL | SDL_WINDOW_FULLSCREEN);
    if (!win || !SDL_GL_CreateContext(win)) {
        printf("no window: %s\n", SDL_GetError());
        return 1;
    }
    /* the ES2 driver without the vertical sync draws into the picture on the screen: there it stays on with the wait */
    SDL_GL_SetSwapInterval(!strcmp(mode, "vsync") || (es && usec));
#define X(R, N, A) \
    if (!(p##N = (R (*) A)SDL_GL_GetProcAddress("gl" #N))) { \
        puts("no gl" #N); \
        return 1; \
    }
    GLF(X)
#undef X
    SDL_SetRelativeMouseMode(SDL_TRUE);
    info = (int (*)(uint64_t *, uint32_t *, uint64_t *))dlsym(RTLD_DEFAULT, es ? "pnd_es2_refresh_info" : "pnd_gl_refresh_info");
    finfo = (int (*)(uint32_t, pnd_gl_frame_times *))dlsym(RTLD_DEFAULT, es ? "pnd_es2_frame_info" : "pnd_gl_frame_info");
    waitfor = (int (*)(uint32_t))dlsym(RTLD_DEFAULT, es ? "pnd_es2_wait_before_refresh" : "pnd_gl_wait_before_refresh");
    if (!info || !finfo || !waitfor) {
        puts("the driver has no refresh calls");
        return 1;
    }
    int frames = !getenv("REFRESHDEMO_NOFRAMES");
    if (frames)
        finfo(0, NULL);
    int64_t t0 = now();
    while (!info(NULL, NULL, NULL) && now() < t0 + 1000000000)
        until(now() + 1000000);
    printf("known after %.0f ms\n", (now() - t0) / 1e6);
    pthread_t th;
    int chk = getenv("REFRESHDEMO_CHECK") != NULL;
    static const float m[16] = { 2.0f / 640, 0, 0, 0, 0, -2.0f / 480, 0, 0, 0, 0, -1, 0, -1, 1, 0, 1 };
    pMatrixMode(GL_PROJECTION);
    pLoadMatrixf(m);
    pEnableClientState(GL_VERTEX_ARRAY);
    pEnableClientState(GL_COLOR_ARRAY);
    pVertexPointer(2, GL_FLOAT, 0, vx);
    pColorPointer(4, GL_UNSIGNED_BYTE, 0, vc);
    /* two seconds first: the start's own frames, the driver's thread placement */
    int64_t start = now() + 2000000000, end = start + (int64_t)(secs * 1e9), tick = now(), prev = 0;
    int turned = 0, n = 0, nl = 0, ns = 0, nd = 0, np = 0, skipped = 0;
    uint32_t f = 0, first = 0;
    double cpu0 = 0;
    for (;;) {
        if (!strcmp(mode, "timer"))
            until(tick += 16666667);
        else if (usec)
            waitfor((uint32_t)usec);
        int64_t t = now();
        if (!first && t >= start) {
            first = f + 1, cpu0 = cpu_of("pnd-refresh");
            if (chk)
                pthread_create(&th, NULL, check, NULL);
        }
        if (t >= end)
            break;
        SDL_Event e;
        while (SDL_PollEvent(&e)) {
            if (e.type == SDL_MOUSEMOTION && e.motion.xrel)
                turned = e.motion.xrel > 0;
            if (e.type == SDL_QUIT)
                end = 0;
        }
        while (now() < t + (int64_t)(work * 1e6))
            ;
        pClearColor(0.1f, 0.1f, 0.3f, 1);
        pClear(GL_COLOR_BUFFER_BIT);
        nv = 0;
        for (int y = 0; y < 480; y += 40)
            for (int x = 0; x < 640; x += 40) {
                int c = ((x + y) / 40 + turned) & 1 ? 255 : 0;
                quad((float)x, (float)y, 40, 40, c, c, 0, 255);
            }
        int solid = nv;
        for (int i = 0; i < layers && i < 100; i++)
            quad(0, 0, 640, 480, 0, 0, 255, 3);
        pDisable(GL_BLEND);
        pDrawArrays(GL_TRIANGLES, 0, solid);
        pEnable(GL_BLEND);
        pBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
        pDrawArrays(GL_TRIANGLES, solid, nv - solid);
        f++;
        rd[f % MAXF] = t;
        SDL_GL_SwapWindow(win);
        pnd_gl_frame_times o;
        if (frames && first && f > first + 8 && finfo(f - 6, &o) == 2) {
            n++;
            if (o.shown_ns) {
                lag[nl++ % MAXF] = ((int64_t)o.shown_ns - rd[(f - 6) % MAXF]) / 1e6;
                spare[ns++ % MAXF] = ((int64_t)o.shown_ns - (int64_t)o.done_ns) / 1e6;
                drawn[nd++ % MAXF] = ((int64_t)o.done_ns - (int64_t)o.swap_ns) / 1e6;
                if (prev)
                    pace[np++ % MAXF] = ((int64_t)o.shown_ns - prev) / 1e6;
                prev = (int64_t)o.shown_ns;
            } else
                skipped++;
        }
    }
    double cpu = cpu_of("pnd-refresh") - cpu0;
    uint64_t t = 0, c = 0;
    uint32_t p = 1;
    info(&t, &p, &c);
    if (chk && first)
        stop = 1, pthread_join(th, NULL);
    printf("%s, %.1f ms of work, %d layers: %.2f frames a second, the screen %.4f Hz, %d never shown, "
           "the watching thread %.2f %% of a core\n", mode, work, layers, (f - first) / secs, 1e9 / p, skipped,
           cpu / secs / 10);
    say("input read to screen", lag, nl);
    say("swap to finished", drawn, nd);
    say("finished to refresh", spare, ns);
    say("from shown to shown", pace, np);
    if (chk) {
        say("times off", errs, nerr);
        say("times off, without sign", abserrs, nerr);
    }
    SDL_Quit();
    return 0;
}
