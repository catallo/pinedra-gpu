/* sdl_es2_test.c - SDL2's OpenGL contexts on the ES2 profile's core: with the ports' SDL2 (ports/runtime)
 * and the ES2 driver's libraries (driver/es2) on the library path, SDL's "pinedra" video driver makes the
 * context through EGL. Runs on the MiSTer with that core loaded:
 *
 *     LD_LIBRARY_PATH=ES2_DRIVER:/media/fat/pinedra/lib LIBGL_DRIVERS_PATH=ES2_DRIVER sdl_es2_test
 *
 * For each kind of context (OpenGL ES 2.0, OpenGL ES 1.1, desktop OpenGL 2.1): the video driver, the
 * renderer and version GL reports, a cleared frame read back, 60 frames with swap interval 0 and 60 with
 * 1 (the time a frame then takes), and a window that changes its size keeping its context. Then SDL's
 * 2D renderer on a window of its own. Each check prints "ok" or "FAILED"; the exit status is the number
 * that failed. */
#include <SDL2/SDL.h>
#include <SDL2/SDL_opengl.h>
#include <stdio.h>
#include <string.h>

static int failed;

static void check(int ok, const char *what)
{
    printf("  %s: %s\n", what, ok ? "ok" : "FAILED");
    failed += !ok;
}

static double now_ms(void)
{
    return 1000.0 * (double)SDL_GetPerformanceCounter() / (double)SDL_GetPerformanceFrequency();
}

/* the GL functions used, from SDL_GL_GetProcAddress: the program links no GL library */
static void (*Clear)(GLbitfield);
static void (*ClearColor)(GLfloat, GLfloat, GLfloat, GLfloat);
static void (*ReadPixels)(GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, void *);
static void (*Viewport)(GLint, GLint, GLsizei, GLsizei);
static const GLubyte *(*GetString)(GLenum);
static GLenum (*GetError)(void);

/* the frame cleared to a colour of its own, read back from the middle */
static int cleared(SDL_Window *w, float r, float g, float b)
{
    unsigned char px[4] = { 0 };
    int ww, wh;
    SDL_GL_GetDrawableSize(w, &ww, &wh);
    Viewport(0, 0, ww, wh);
    ClearColor(r, g, b, 1);
    Clear(GL_COLOR_BUFFER_BIT);
    ReadPixels(ww / 2, wh / 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
    return GetError() == GL_NO_ERROR && px[0] == (int)(r * 255 + .5f) && px[1] == (int)(g * 255 + .5f) &&
           px[2] == (int)(b * 255 + .5f);
}

/* n frames with the swap interval given: milliseconds a frame */
static double frames(SDL_Window *w, int interval, int n)
{
    double t;
    int i;
    SDL_GL_SetSwapInterval(interval);
    cleared(w, 0, 0, 0);
    SDL_GL_SwapWindow(w);
    t = now_ms();
    for (i = 0; i < n; i++) {
        cleared(w, (float)(i % 2), 0.5f, 0);
        SDL_GL_SwapWindow(w);
    }
    return (now_ms() - t) / n;
}

static void context(const char *name, int profile, int major, int minor)
{
    SDL_Window *w;
    SDL_GLContext c;
    char what[128];
    double t0, t1;
    int ww, wh;

    printf("%s\n", name);
    SDL_GL_ResetAttributes();
    SDL_GL_SetAttribute(SDL_GL_CONTEXT_PROFILE_MASK, profile);
    SDL_GL_SetAttribute(SDL_GL_CONTEXT_MAJOR_VERSION, major);
    SDL_GL_SetAttribute(SDL_GL_CONTEXT_MINOR_VERSION, minor);
    SDL_GL_SetAttribute(SDL_GL_DEPTH_SIZE, 24);
    w = SDL_CreateWindow(name, 0, 0, 640, 480, SDL_WINDOW_OPENGL);
    c = w ? SDL_GL_CreateContext(w) : NULL;
    snprintf(what, sizeof what, "window and context (%s)", c ? "" : SDL_GetError());
    check(c != NULL, what);
    if (!c) {
        if (w) {
            SDL_DestroyWindow(w);
        }
        return;
    }
    *(void **)&Clear = SDL_GL_GetProcAddress("glClear");
    *(void **)&ClearColor = SDL_GL_GetProcAddress("glClearColor");
    *(void **)&ReadPixels = SDL_GL_GetProcAddress("glReadPixels");
    *(void **)&Viewport = SDL_GL_GetProcAddress("glViewport");
    *(void **)&GetString = SDL_GL_GetProcAddress("glGetString");
    *(void **)&GetError = SDL_GL_GetProcAddress("glGetError");
    check(Clear && ClearColor && ReadPixels && Viewport && GetString && GetError, "SDL_GL_GetProcAddress");
    if (!GetString) {
        SDL_GL_DeleteContext(c);
        SDL_DestroyWindow(w);
        return;
    }
    printf("  %s, %s, %s\n", SDL_GetCurrentVideoDriver(), GetString(GL_RENDERER), GetString(GL_VERSION));
    check(strstr((const char *)GetString(GL_RENDERER), "Pinedra GPU") != NULL, "the renderer is Pinedra's");
    check(cleared(w, 1, 0.5f, 0.25f), "a cleared frame reads back");
    SDL_GL_SwapWindow(w);
    t0 = frames(w, 0, 60);
    t1 = frames(w, 1, 60);
    printf("  a frame: %.2f ms with swap interval 0, %.2f ms with 1\n", t0, t1);
    check(t1 > 14 && t1 < 40, "swap interval 1 waits for the screen");
    check(t0 < t1, "swap interval 0 does not");
    SDL_SetWindowSize(w, 320, 240);
    SDL_GL_SwapWindow(w); /* the new size from the next frame on */
    SDL_GL_GetDrawableSize(w, &ww, &wh);
    check(ww == 320 && wh == 240 && cleared(w, 0, 1, 0), "a window of 320x240 keeps its context");
    SDL_GL_SwapWindow(w);
    SDL_GL_DeleteContext(c);
    SDL_DestroyWindow(w);
}

int main(void)
{
    SDL_Window *w;
    SDL_Renderer *r;
    SDL_RendererInfo ri;
    Uint32 px = 0;
    SDL_Rect mid = { 320, 240, 1, 1 };

    if (SDL_Init(SDL_INIT_VIDEO) < 0) {
        printf("SDL_Init: %s\n", SDL_GetError());
        return 1;
    }
    context("OpenGL ES 2.0", SDL_GL_CONTEXT_PROFILE_ES, 2, 0);
    context("OpenGL ES 1.1", SDL_GL_CONTEXT_PROFILE_ES, 1, 1);
    context("OpenGL 2.1", 0, 2, 1);

    printf("SDL's 2D renderer\n");
    SDL_GL_ResetAttributes();
    w = SDL_CreateWindow("2D", 0, 0, 640, 480, 0);
    r = w ? SDL_CreateRenderer(w, -1, SDL_RENDERER_ACCELERATED) : NULL;
    check(r && !SDL_GetRendererInfo(r, &ri) && strcmp(ri.name, "opengl") == 0, "the opengl renderer");
    if (r) {
        SDL_SetRenderDrawColor(r, 0, 128, 255, 255);
        SDL_RenderClear(r);
        SDL_RenderReadPixels(r, &mid, SDL_PIXELFORMAT_ARGB8888, &px, 4);
        SDL_RenderPresent(r);
        check(px == 0xFF0080FFu, "a cleared frame reads back");
        SDL_DestroyRenderer(r);
    }
    if (w) {
        SDL_DestroyWindow(w);
    }
    SDL_Quit();
    printf("%d failed\n", failed);
    return failed;
}
