// SPDX-License-Identifier: GPL-3.0-only
/* calls.c - what the GL calls of a program cost its thread: calls [PICTURES [WARM_UP]]
 * Each picture has the calls of a picture of a 3D game (OpenCE): 250 glDrawElements, 12 of them from the program's own memory,
 * with 117 changes of program, 370 of texture, 185 glUniform4fv (vertex programs with up to 192 vec4), 200 glVertexAttribPointer
 * and 250 changes of other state. The triangles are smaller than a pixel: the thread that draws has little to do, and only the
 * calling thread is measured. With PND_ES2_THREAD=1, as games run. Prints the thread's CPU time for a picture.
 * To count instructions instead, count between the start of counted() and that of now(), which follows it. */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
enum { W = 64, H = 64, DRAWS = 250, PROGRAMS = 40, TEXTURES = 60, CUBES = 6, BUFFERS = 12 };
static struct { GLuint p; GLint c, f; int size, tex, cube; } pr[PROGRAMS];
static GLuint tx[TEXTURES], cu[CUBES], vb[BUFFERS], ib;
static float c[192][4], own[4][8];
static const unsigned short quad[6] = {0, 1, 2, 2, 1, 3};
static unsigned seed;
static unsigned rnd(unsigned n) { seed = seed * 1103515245u + 12345u; return (seed >> 16) % n; }
static GLuint shader(GLenum t, const char *s)
{
    GLuint h = glCreateShader(t);
    GLint ok;
    glShaderSource(h, 1, &s, 0);
    glCompileShader(h);
    glGetShaderiv(h, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char l[999];
        glGetShaderInfoLog(h, sizeof l, 0, l);
        puts(l);
        exit(1);
    }
    return h;
}
static void programs(void)
{
    static const int sizes[] = {16, 24, 40, 40, 64, 64, 96, 192};
    char s[4096];
    for (int i = 0; i < PROGRAMS; i++) {
        const int n = sizes[i % 8], t = 1 + i % 4, cube = i % 5 == 4;
        GLint ok;
        pr[i].size = n, pr[i].tex = t, pr[i].cube = cube;
        pr[i].p = glCreateProgram();
        // the last vec4 is read, so the array keeps its size
        snprintf(s, sizeof s, "attribute vec4 v0, v1, v2, v3; uniform vec4 c[%d]; varying vec4 a, b; varying vec3 n;"
                 "void main() { gl_Position = vec4(v0.xyz * 0.001 + c[%d].xyz * 0.001, 1.0); a = v1 * c[%d] + c[%d]; b = v2 * c[%d] + c[%d]; n = v3.xyz; }",
                 n, i % 5, i % 7 + 1, n - 1, i % 3, n / 2);
        glAttachShader(pr[i].p, shader(GL_VERTEX_SHADER, s));
        int k = snprintf(s, sizeof s, "precision mediump float; varying vec4 a, b; varying vec3 n; uniform vec4 f[7]; uniform sampler2D t0, t1, t2; uniform %s t3;"
                         "void main() { vec4 r = a * f[0] + f[%d]; ", cube ? "samplerCube" : "sampler2D", i % 6 + 1);
        for (int j = 0; j < t - cube; j++)
            k += snprintf(s + k, sizeof s - k, "r = r * texture2D(t%d, b.%s) + f[%d];", j == 3 ? 3 : j, j & 1 ? "xy" : "zw", j + 1);
        if (cube)
            k += snprintf(s + k, sizeof s - k, "r += textureCube(t3, n);");
        snprintf(s + k, sizeof s - k, "gl_FragColor = r + f[6]; }");
        glAttachShader(pr[i].p, shader(GL_FRAGMENT_SHADER, s));
        for (int j = 0; j < 4; j++) {
            snprintf(s, sizeof s, "v%d", j);
            glBindAttribLocation(pr[i].p, j, s);
        }
        glLinkProgram(pr[i].p);
        glGetProgramiv(pr[i].p, GL_LINK_STATUS, &ok);
        if (!ok) {
            glGetProgramInfoLog(pr[i].p, sizeof s, 0, s);
            puts(s);
            exit(1);
        }
        glUseProgram(pr[i].p);
        for (int j = 0; j < 4; j++) {
            snprintf(s, sizeof s, "t%d", j);
            glUniform1i(glGetUniformLocation(pr[i].p, s), j);
        }
        pr[i].c = glGetUniformLocation(pr[i].p, "c");
        pr[i].f = glGetUniformLocation(pr[i].p, "f");
        glUniform4fv(pr[i].c, n, c[0]);
        glUniform4fv(pr[i].f, 7, c[0]);
    }
}
static void load(void)
{
    static unsigned char px[16 * 16 * 4];
    static float v[256][8];
    static unsigned short ix[3 * 64];
    glGenTextures(TEXTURES, tx);
    glGenTextures(CUBES, cu);
    for (int i = 0; i < (int)sizeof px; i++)
        px[i] = rnd(256);
    for (int i = 0; i < TEXTURES + CUBES; i++) {
        const GLenum t = i < TEXTURES ? GL_TEXTURE_2D : GL_TEXTURE_CUBE_MAP;
        glBindTexture(t, i < TEXTURES ? tx[i] : cu[i - TEXTURES]);
        for (int f = 0; f < (i < TEXTURES ? 1 : 6); f++)
            glTexImage2D(i < TEXTURES ? t : GL_TEXTURE_CUBE_MAP_POSITIVE_X + f, 0, GL_RGBA, 16, 16, 0, GL_RGBA, GL_UNSIGNED_BYTE, px);
        glGenerateMipmap(t);
        glTexParameteri(t, GL_TEXTURE_MIN_FILTER, i % 7 ? GL_LINEAR_MIPMAP_LINEAR : GL_LINEAR);
        glTexParameteri(t, GL_TEXTURE_WRAP_S, i % 3 ? GL_REPEAT : GL_CLAMP_TO_EDGE);
        glTexParameteri(t, GL_TEXTURE_WRAP_T, i % 3 ? GL_REPEAT : GL_CLAMP_TO_EDGE);
    }
    glGenBuffers(BUFFERS, vb);
    for (int i = 0; i < 256; i++)
        for (int j = 0; j < 8; j++)
            v[i][j] = rnd(100) / 100.f;
    for (int i = 0; i < BUFFERS; i++) {
        glBindBuffer(GL_ARRAY_BUFFER, vb[i]);
        glBufferData(GL_ARRAY_BUFFER, sizeof v, v, GL_STATIC_DRAW);
    }
    for (int i = 0; i < 3 * 64; i++)
        ix[i] = rnd(100);
    glGenBuffers(1, &ib);
    glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, ib);
    glBufferData(GL_ELEMENT_ARRAY_BUFFER, sizeof ix, ix, GL_STATIC_DRAW);
    for (int i = 0; i < 4; i++)
        glEnableVertexAttribArray(i);
}
/* the program keeps a copy of the state, as games do, and calls GL only where something changes */
static struct { GLuint tex[4][2]; int unit, prog, vb, blend, mask, func, cull; } is;
static void bind(int u, int cube, GLuint t)
{
    if (is.tex[u][cube] == t)
        return;
    if (is.unit != u)
        glActiveTexture(GL_TEXTURE0 + u), is.unit = u;
    glBindTexture(cube ? GL_TEXTURE_CUBE_MAP : GL_TEXTURE_2D, t);
    is.tex[u][cube] = t;
}
static void pointers(const char *at)
{
    for (int i = 0; i < 4; i++)
        glVertexAttribPointer(i, i ? 2 : 3, GL_FLOAT, 0, 32, at + (i ? 4 + 8 * i : 0));
}
static void picture(int n)
{
    seed = 7 + n;
    glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
    int k = 0;
    for (int d = 0; d < DRAWS; d++) {
        if (rnd(100) < 48)
            k = rnd(PROGRAMS);
        for (int u = 0; u < pr[k].tex; u++) // most draws share some of the textures with the one before
            if (u == pr[k].tex - 1 && pr[k].cube)
                bind(3, 1, cu[rnd(CUBES)]);
            else if (rnd(100) < 57)
                bind(u, 0, tx[rnd(TEXTURES)]);
        if (rnd(100) < 40) {
            const int b = rnd(100) < 50, m = !b, f = rnd(100) < 50 ? GL_EQUAL : GL_LEQUAL, l = rnd(100) < 80;
            if (b != is.blend)
                (b ? glEnable : glDisable)(GL_BLEND), glBlendFunc(b ? GL_SRC_ALPHA : GL_ONE, GL_ONE), is.blend = b;
            if (m != is.mask)
                glDepthMask(m), is.mask = m;
            if (f != is.func)
                glDepthFunc(f), is.func = f;
            if (l != is.cull)
                (l ? glEnable : glDisable)(GL_CULL_FACE), is.cull = l;
        }
        if (k != is.prog)
            glUseProgram(pr[k].p), is.prog = k;
        if (rnd(100) < 57) {
            const int n = pr[k].size < 20 ? pr[k].size : 4 + rnd(16), at = rnd(pr[k].size - n + 1);
            c[at][0] = rnd(1000) / 1000.f, c[at + n - 1][1] = rnd(1000) / 1000.f;
            glUniform4fv(pr[k].c + at, n, c[at]);
        }
        if (rnd(100) < 18) {
            const float f[4] = {rnd(1000) / 1000.f, 0, 0, 1};
            glUniform4fv(pr[k].f + rnd(7), 1, f);
        }
        if (d % 21 == 20) { // text and sprites
            glBindBuffer(GL_ARRAY_BUFFER, 0), glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, 0), is.vb = -1;
            pointers((const char *)own);
            glDrawElements(GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, quad);
            glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, ib);
            continue;
        }
        const int v = is.vb < 0 || rnd(100) < 14 ? (int)rnd(BUFFERS) : is.vb;
        if (v != is.vb)
            glBindBuffer(GL_ARRAY_BUFFER, vb[v]), is.vb = v, pointers(0);
        glDrawElements(GL_TRIANGLES, 3 * (1 + rnd(8)), GL_UNSIGNED_SHORT, (void *)(size_t)(6 * rnd(32)));
    }
}
__attribute__((noinline)) void counted(int n) { picture(n); }
static double now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t);
    return t.tv_sec * 1e3 + t.tv_nsec * 1e-6;
}
static int less(const void *a, const void *b) { return *(double *)a < *(double *)b ? -1 : *(double *)a > *(double *)b; }
int main(int argc, char **argv)
{
    static const EGLint ca[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8,
                                EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_DEPTH_SIZE, 24, EGL_NONE},
                        sa[] = {EGL_WIDTH, W, EGL_HEIGHT, H, EGL_NONE}, xa[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    const int pictures = argc > 1 ? atoi(argv[1]) : 400, warm = argc > 2 ? atoi(argv[2]) : 20;
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLConfig g;
    EGLint n;
    double *t = calloc(pictures, sizeof *t);
    if (!t || !eglInitialize(d, 0, 0) || !eglChooseConfig(d, ca, &g, 1, &n) || !n)
        return 1;
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLSurface s = eglCreatePbufferSurface(d, g, sa);
    EGLContext x = eglCreateContext(d, g, EGL_NO_CONTEXT, xa);
    eglMakeCurrent(d, s, s, x);
    is.unit = is.prog = is.vb = is.blend = is.mask = is.func = is.cull = -1;
    load();
    programs();
    glActiveTexture(GL_TEXTURE0), is.unit = 0;
    glEnable(GL_DEPTH_TEST);
    is.vb = 0;
    glBindBuffer(GL_ARRAY_BUFFER, vb[0]);
    pointers(0);
    for (int i = -warm; i < pictures; i++) {
        const double a = now();
        (i < 0 ? picture : counted)(i & 3);
        if (i >= 0)
            t[i] = now() - a;
        eglSwapBuffers(d, s);
    }
    const GLenum e = glGetError();
    if (e) {
        printf("error %x\n", e);
        return 1;
    }
    qsort(t, pictures, sizeof *t, less);
    printf("the thread's CPU time for a picture: median %.3f ms, least %.3f ms\n", t[pictures / 2], t[0]);
    return 0;
}
