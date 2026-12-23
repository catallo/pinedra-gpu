/* SPDX-License-Identifier: LGPL-3.0-only
 * splash.c - The start animation on Pinedra GPU's core with the OpenGL ES 2 profile: the GL driver's
 * animation (driver/src/splash.c) as a program of the core's own, which a game's start script runs before
 * the game. That core's driver is Mesa's and plays none.
 *
 *     splash [--size WxH] [--turn 90|180|270] [--check]
 *
 * --size is the pbuffer's, 640 x 480 without it: a start script whose game draws at another size gives that one.
 *
 * The scene draws with OpenGL ES 1.1 on a pbuffer, which eglSwapBuffers shows (sdk/docs/12-opengl-es2.md,
 * "Without SDL"): the start script has set the driver's environment (LD_LIBRARY_PATH, LIBGL_DRIVERS_PATH,
 * EGL_PLATFORM, LIBGL_ALWAYS_SOFTWARE, GALLIUM_DRIVER). The corner names the core, "es2" with its version,
 * its clock, and the driver's number this program was built with. As in the GL driver: PND_SPLASH=0 plays
 * nothing, PND_SPLASH=1 always, otherwise once after each core load (the same mark, /tmp/pinedra_splash);
 * PND_SPLASH_TURN as --turn; a gamepad's button fades it out early (through SDL 2, where the program finds
 * its library: none, no early end). It ends with 0 also when it played nothing; 1: no context on the core.
 * --check draws the picture of second 5 once, shows nothing, and ends with 0 if the driver drew it and it is
 * not black (driver/es2/tests/run.sh, on the core's C model).
 */
#define _GNU_SOURCE             /* RTLD_DEFAULT */
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES/gl.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <stdint.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

/* the core's control block (doc/CORE.md section 6): its tag, its version and its clock */
#define CTRL 0x31000000u
static uint32_t tag, ver_lo, ver_hi;

static void core_read(void)
{
    int fd = open("/dev/mem", O_RDONLY | O_SYNC);
    if (fd < 0)
        return;
    volatile uint32_t *m = mmap(NULL, 4096, PROT_READ, MAP_SHARED, fd, CTRL);
    if (m != MAP_FAILED) {
        tag = m[0x10 / 4], ver_lo = m[0x58 / 4], ver_hi = m[0x5C / 4];
        munmap((void *)m, 4096);
    }
    close(fd);
}

/* "PES2" the core with the ES 2 profile, "PNDR" the GL core; another core's line has no kind */
static const char *core_kind(void)
{
    return tag == 0x32534550u ? "es2" : tag == 0x52444E50u ? "ogl" : "";
}

static int core_mhz(void)
{
    unsigned mhz = ver_hi >> 16;
    return !tag ? 0 : mhz >= 50 && mhz <= 400 ? (int)mhz : 100;
}

/* the scene: GL 1.x with arrays, all of it in OpenGL ES 1.1 but for three calls that take doubles there */
#define glFrustum glFrustumf
#define glOrtho glOrthof
#define glClearDepth glClearDepthf
#define SPLASH_STANDALONE
#define SPLASH_GL_INCLUDED
#define SPLASH_CORE_KIND core_kind()
#define SPLASH_CORE_MHZ core_mhz()
#ifdef DRIVER_VERSION
#define SPLASH_DRIVER DRIVER_VERSION
#endif
#include "../../driver/src/splash.c"

int pnd_gl_core_version(char *buf, int n)
{
    if (!tag || (!ver_lo && !(ver_hi & 0xFFFF)))
        return 0;
    return snprintf(buf, (size_t)n, "%u.%u.%u", ver_hi & 0xFFFF, ver_lo >> 16, ver_lo & 0xFFFF);
}

/* as the GL driver's splash_wanted: once after each core load, by /tmp/CORENAME's time */
static int wanted(void)
{
    const char *e = getenv("PND_SPLASH");
    if (e && e[0] == '0')
        return 0;
    if (e && e[0] == '1')
        return 1;
    struct stat st;
    if (stat("/tmp/CORENAME", &st) != 0)
        return 0;
    char now[48], seen[48] = "";
    snprintf(now, sizeof now, "%lld.%09ld", (long long)st.st_mtim.tv_sec, (long)st.st_mtim.tv_nsec);
    FILE *f = fopen("/tmp/pinedra_splash", "r");
    if (f) {
        if (!fgets(seen, sizeof seen, f))
            seen[0] = 0;
        fclose(f);
    }
    if (!strcmp(now, seen))
        return 0;
    f = fopen("/tmp/pinedra_splash", "w");
    if (f) {
        fputs(now, f);
        fclose(f);
    }
    return 1;
}

static double now_s(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

/* the gamepads, through SDL 2 as the games read them (on the MiSTer the runtime's, whose pads are the core's):
 * loaded at the start if it is there, so that the program builds and runs without it */
static struct {
    int (*Init)(uint32_t);
    void (*Quit)(void);
    void (*JoystickUpdate)(void);
    int (*NumJoysticks)(void);
    void *(*JoystickOpen)(int);
    int (*JoystickNumButtons)(void *);
    uint8_t (*JoystickGetButton)(void *, int);
} sdl;

static int pads_open(void)
{
    void *l = dlopen("libSDL2-2.0.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!l)
        return 0;
    sdl.Init = (int (*)(uint32_t))dlsym(l, "SDL_Init");
    sdl.Quit = (void (*)(void))dlsym(l, "SDL_Quit");
    sdl.JoystickUpdate = (void (*)(void))dlsym(l, "SDL_JoystickUpdate");
    sdl.NumJoysticks = (int (*)(void))dlsym(l, "SDL_NumJoysticks");
    sdl.JoystickOpen = (void *(*)(int))dlsym(l, "SDL_JoystickOpen");
    sdl.JoystickNumButtons = (int (*)(void *))dlsym(l, "SDL_JoystickNumButtons");
    sdl.JoystickGetButton = (uint8_t (*)(void *, int))dlsym(l, "SDL_JoystickGetButton");
    if (!sdl.Init || !sdl.Quit || !sdl.JoystickUpdate || !sdl.NumJoysticks || !sdl.JoystickOpen
        || !sdl.JoystickNumButtons || !sdl.JoystickGetButton)
        return 0;
    setenv("SDL_JOYSTICK_ALLOW_BACKGROUND_EVENTS", "1", 1);
    return sdl.Init(0x00000200u) == 0;      /* SDL_INIT_JOYSTICK */
}

static int pressed(void)
{
    sdl.JoystickUpdate();
    for (int i = 0; i < sdl.NumJoysticks(); i++) {
        void *j = sdl.JoystickOpen(i);      /* (opened once: SDL counts the references) */
        for (int b = 0; j && b < sdl.JoystickNumButtons(j); b++)
            if (sdl.JoystickGetButton(j, b))
                return 1;
    }
    return 0;
}

int main(int argc, char **argv)
{
    int w = 640, h = 480, turn = getenv("PND_SPLASH_TURN") ? atoi(getenv("PND_SPLASH_TURN")) : 0, check = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--size") && i + 1 < argc)
            sscanf(argv[++i], "%dx%d", &w, &h);
        else if (!strcmp(argv[i], "--turn") && i + 1 < argc)
            turn = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--check"))
            check = 1;
        else {
            fprintf(stderr, "usage: %s [--size WxH] [--turn 90|180|270] [--check]\n", argv[0]);
            return 2;
        }
    }
    if (w < 64 || h < 64 || w > 1920 || h > 1080)
        w = 640, h = 480;
    if (!check && !wanted())
        return 0;
    core_read();
    /* What the driver does for every program at its start is the game's to get, not this program's: nothing of
     * the performance overlay over the animation, and the TV's game mode, a fixed frame rate's screen mode,
     * FreeSync and HDR only at the game's first pictures (a TV goes black for a moment when it switches: the GL
     * driver holds them back the same way). The pictures with the vertical sync, whatever the game takes */
    setenv("PND_HUD", "0", 1);
    setenv("PND_TV_GAME", "0", 1);
    setenv("PND_VSYNC", "1", 1);
    unsetenv("PND_HZ");
    unsetenv("PND_VRR");
    unsetenv("PND_HDR");
    unsetenv("PND_ES2_VSYNC");

    EGLDisplay d = eglGetPlatformDisplay(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, NULL);
    const EGLint want[] = { EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES_BIT,
                            EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_DEPTH_SIZE, 24,
                            EGL_STENCIL_SIZE, 8, EGL_NONE };
    const EGLint size[] = { EGL_WIDTH, w, EGL_HEIGHT, h, EGL_NONE };
    const EGLint es1[] = { EGL_CONTEXT_CLIENT_VERSION, 1, EGL_NONE };
    EGLConfig config;
    EGLint n = 0;
    if (d == EGL_NO_DISPLAY || !eglInitialize(d, NULL, NULL) || !eglBindAPI(EGL_OPENGL_ES_API)
        || !eglChooseConfig(d, want, &config, 1, &n) || n < 1) {
        fprintf(stderr, "splash: no EGL configuration (0x%x)\n", (unsigned)eglGetError());
        return 1;
    }
    EGLSurface screen = eglCreatePbufferSurface(d, config, size);
    EGLContext ctx = eglCreateContext(d, config, EGL_NO_CONTEXT, es1);
    if (screen == EGL_NO_SURFACE || ctx == EGL_NO_CONTEXT || !eglMakeCurrent(d, screen, screen, ctx)) {
        fprintf(stderr, "splash: no context (0x%x)\n", (unsigned)eglGetError());
        return 1;
    }
    /* without the core Mesa draws in software and nothing is shown: nothing to play */
    const char *r = (const char *)glGetString(GL_RENDERER);
    if (!r || !strstr(r, "Pinedra")) {
        fprintf(stderr, "splash: the renderer is \"%s\", not the core's\n", r ? r : "");
        return 1;
    }
    if (check) {
        splash_turn(turn);
        splash_init(w, h);
        if (!vb)
            return 1;
        splash_frame(5.0f);
        unsigned char *px = malloc((size_t)w * h * 4);
        long lit = 0;
        if (px) {
            glPixelStorei(GL_PACK_ALIGNMENT, 1);
            glReadPixels(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, px);
            for (long i = 0; i < (long)w * h; i++)
                lit += px[4 * i] > 32 || px[4 * i + 1] > 32 || px[4 * i + 2] > 32;
        }
        printf("splash: %ld of %ld pixels lit at second 5, drawn by \"%s\"\n", lit, (long)w * h, r);
        return lit * 50 > (long)w * h ? 0 : 1;      /* more than 2 %: the lockup and its reflection are about 5 */
    }
    int pad = pads_open();
    /* every refresh; every other one if the frames take longer than a refresh (the driver's own call) */
    void (*interval)(int) = (void (*)(int))dlsym(RTLD_DEFAULT, "pnd_es2_swap_interval");
    if (interval)
        interval(1);

    splash_turn(turn);
    splash_init(w, h);
    if (!vb)
        return 1;
    double t0 = now_s(), t_pace = t0;
    float skip_t = -1;
    unsigned frames = 0;
    int held = pad && pressed();        /* a button still down from the menu is no press */
    for (;;) {
        float t = (float)(now_s() - t0);
        if (pad && skip_t < 0) {
            int p = pressed();
            if (p && !held)
                skip_t = t;
            held = held && p;
        }
        if (skip_t >= 0)
            skip_dim = sat(1 - (t - skip_t) / 0.35f);
        int last = t >= DURATION || (skip_t >= 0 && t - skip_t >= 0.35f);
        splash_frame(last ? DURATION : t);
        eglSwapBuffers(d, screen);
        frames++;
        if (frames == 20)
            t_pace = now_s();
        if (frames == 50 && interval && (now_s() - t_pace) / 30 > 0.0175)
            interval(2);
        if (last)
            break;
    }
    if (getenv("PND_STATS"))
        fprintf(stderr, "splash: %u frames in %.2f s%s on \"%s\", core %s\n", frames, now_s() - t0,
                skip_t >= 0 ? " (skipped)" : "", r, core_kind());
    if (pad)
        sdl.Quit();
    eglMakeCurrent(d, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    eglTerminate(d);
    return 0;
}
