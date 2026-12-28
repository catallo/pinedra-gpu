// SPDX-License-Identifier: GPL-3.0-only
/* On-device ES2 vertex regression tests, independent of gmloader and game data.
 * Keep the complete pixel buffers so byte comparisons require no hash assumptions. */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <stddef.h>

#define MUST(c)                                                                                              \
    do {                                                                                                     \
        if (!(c)) {                                                                                          \
            fprintf(stderr, "failure at line %d: %s\n", __LINE__, #c);                                       \
            exit(3);                                                                                         \
        }                                                                                                    \
    } while (0)
enum { S = 96, MAX = 4096 };
struct vertex {
    float x, y, z;
    uint8_t color[4];
    float u, v;
};
_Static_assert(sizeof(struct vertex) == 24, "unexpected vertex size");
static struct vertex v[MAX];
static uint16_t idx[MAX];
static GLuint buffer;
static int uv_at = 1; /* the place of uv among the program's inputs; the colour has the other of 1 and 2 */
static uint8_t pixels[S * S * 4];
static GLuint shader(GLenum type, const char *s)
{
    GLuint a = glCreateShader(type);
    GLint ok;
    glShaderSource(a, 1, &s, NULL);
    glCompileShader(a);
    glGetShaderiv(a, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[2048];
        glGetShaderInfoLog(a, sizeof log, NULL, log);
        puts(log);
    }
    MUST(ok);
    return a;
}

static void setup(void)
{
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLint n;
    EGLConfig conf;
    EGLint ca[] = {EGL_SURFACE_TYPE,
                   EGL_PBUFFER_BIT,
                   EGL_RENDERABLE_TYPE,
                   EGL_OPENGL_ES2_BIT,
                   EGL_RED_SIZE,
                   8,
                   EGL_BLUE_SIZE,
                   8,
                   EGL_GREEN_SIZE,
                   8,
                   EGL_ALPHA_SIZE,
                   8,
                   EGL_NONE},
           sa[] = {EGL_WIDTH, S, EGL_HEIGHT, S, EGL_NONE}, xa[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    MUST(eglInitialize(d, NULL, NULL));
    MUST(eglChooseConfig(d, ca, &conf, 1, &n) && n);
    MUST(eglBindAPI(EGL_OPENGL_ES_API));
    EGLSurface s = eglCreatePbufferSurface(d, conf, sa);
    EGLContext c = eglCreateContext(d, conf, EGL_NO_CONTEXT, xa);
    MUST(c && s && eglMakeCurrent(d, s, s, c));
    const char *r = (const char *)glGetString(GL_RENDERER);
    MUST(r && strstr(r, "Pinedra GPU ES2"));
    printf("Renderer %s, %s\n", r, glGetString(GL_VERSION));
    GLuint p = glCreateProgram();
    GLint ok;
    glAttachShader(p, shader(GL_VERTEX_SHADER, "attribute vec3 pos;attribute vec2 uv;attribute vec4 col;"
                                               "varying mediump vec2 t;varying mediump vec4 rgba;"
                                               "void main(){gl_Position=vec4(pos,1.);t=uv;rgba=col;}"));
    glAttachShader(p, shader(GL_FRAGMENT_SHADER, "precision mediump float;varying vec2 t;varying vec4 rgba;"
                                                 "void main(){gl_FragColor=vec4(t,1.,1.)*rgba;}"));
    glBindAttribLocation(p, 0, "pos");
    glBindAttribLocation(p, uv_at, "uv");
    glBindAttribLocation(p, 3 - uv_at, "col");
    glLinkProgram(p);
    glGetProgramiv(p, GL_LINK_STATUS, &ok);
    MUST(ok);
    glUseProgram(p);
    glGenBuffers(1, &buffer);
    for (int k = 0; k < 3; k++)
        glEnableVertexAttribArray(k);
    glDisable(GL_DITHER);
    glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
    glClearColor(.22, .33, .55, .74);
    MUST(!glGetError());
}
enum mode {
    PAIR_A,
    PAIR_B,
    COLOR_SEAM,
    UV_SEAM,
    CLIP_X,
    CLIP_Z,
    CULL_BACK,
    BLEND,
    OFFSET,
    ALPHA_SEAM,
    SCISSOR,
    OVERLAP,
    SUBPIXEL,
    DEGENERATE,
    CULL_FRONT,
    POSITION_SEAM,
    INDEXED,
    REVERSED,
    STRIP,
    MODE_COUNT
};

static void render(enum mode mode, int count, int epoch, int vbo)
{
    const int first = mode == OFFSET ? 7 : 0;
    int n = ((count + 5) / 6) * 6;
    MUST(n + first < MAX);
    const float step = n > 768 ? .07f : n > 128 ? .18f : .42f;
    const int side = (int)(1.85f / step);
    glDisable(GL_SCISSOR_TEST);
    glDisable(GL_BLEND);
    glDisable(GL_CULL_FACE);
    glViewport(0, 0, S, S);
    glClear(GL_COLOR_BUFFER_BIT);
    if (mode == CULL_BACK || mode == CULL_FRONT) {
        glEnable(GL_CULL_FACE);
        glCullFace(mode == CULL_BACK ? GL_BACK : GL_FRONT);
    }
    if (mode == BLEND || mode == ALPHA_SEAM || mode == OVERLAP)
        glEnable(GL_BLEND);
    if (mode == SCISSOR) {
        glViewport(3, 5, S - 10, S - 8);
        glEnable(GL_SCISSOR_TEST);
        glScissor(6, 3, S - 20, S - 10);
    }
    for (int a = 0; a < n / 6; a++) {
        float x = -.93f + step * (a % side) + .013f * epoch, y = -.88f + step * ((a / side) % side);
        float w = step * (mode == OVERLAP ? 1.5f : .87f);
        if (mode == CLIP_X)
            x += a % 3 == 0 ? -.70f : .6f;
        if (mode == SUBPIXEL && a % 3 == 1)
            w = .006f;
        if (mode == DEGENERATE && a % 2 == 1)
            w = 0;
        struct vertex q[4];
        for (int k = 0; k < 4; k++) {
            int right = k == 1 || k == 3, top = k >= 2;
            q[k] = (struct vertex){
                x + right * w,        y + top * w,         mode == CLIP_Z && right ? -1.5f : 0,
                {255, 255, 255, 255}, right ? .94f : .07f, top ? .87f : .02f};
            if (mode != PAIR_A && mode != PAIR_B && mode != ALPHA_SEAM) {
                q[k].color[0] = 179 + ((k * 3 + a * 5 + epoch) % 70);
                q[k].color[1] = 60 + k * 55;
                q[k].color[2] = 220 - epoch * 50;
                q[k].color[3] = 90 + k * 53;
            }
        }
        static const int g[][6] = {{0, 1, 3, 3, 2, 0}, {0, 1, 2, 1, 3, 2}};
        int pat = mode == PAIR_A ? 0 : mode == PAIR_B ? 1 : a % 2;
        if ((mode == CULL_BACK || mode == CULL_FRONT) && a % 2) {
            struct vertex temp = q[0];
            q[0] = q[3];
            q[3] = temp;
        }
        struct vertex *t = &v[first + 6 * a];
        for (int k = 0; k < 6; k++)
            t[k] = q[g[pat][k]];
        /* Duplicates that agree in position alone must use the original path. */
        if (a == n / 6 - 1) {
            if (mode == COLOR_SEAM)
                t[3].color[2] ^= 255;
            if (mode == UV_SEAM)
                t[5].u += .32f;
            if (mode == ALPHA_SEAM)
                t[5].color[3] = 45;
            if (mode == POSITION_SEAM)
                t[3].x += .07f;
        }
    }
    glBindBuffer(GL_ARRAY_BUFFER, vbo ? buffer : 0);
    if (vbo)
        glBufferData(GL_ARRAY_BUFFER, (n + first) * sizeof(*v), v, GL_STREAM_DRAW);
    uintptr_t base = vbo ? 0 : (uintptr_t)v;
    glVertexAttribPointer(0, 3, GL_FLOAT, 0, 24, (void *)base);
    glVertexAttribPointer(uv_at, 2, GL_FLOAT, 0, 24, (void *)(base + 16));
    glVertexAttribPointer(3 - uv_at, 4, GL_UNSIGNED_BYTE, 1, 24, (void *)(base + 12));
    if (mode == INDEXED || mode == REVERSED) {
        for (int i = 0; i < count; i++)
            idx[i] = mode == INDEXED ? i : count - i - 1;
        glDrawElements(GL_TRIANGLES, count, GL_UNSIGNED_SHORT, idx);
    } else
        glDrawArrays(mode == STRIP ? GL_TRIANGLE_STRIP : GL_TRIANGLES, first, count);
    glReadPixels(0, 0, S, S, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    MUST(!glGetError());
}

int main(int argc, char **argv)
{
    MUST(argc == 2 || argc == 3);
    if (argc == 3) /* "colour": position, colour, uv, as GameMaker's programs declare them */
        uv_at = strcmp(argv[2], "colour") ? 1 : 2;
    setvbuf(stdout, NULL, _IOLBF, 0);
    setup();
    char path[512];
    snprintf(path, sizeof path, "%s/geometry.bin", argv[1]);
    FILE *f = fopen(path, "wb");
    MUST(f);
    snprintf(path, sizeof path, "%s/geometry.csv", argv[1]);
    FILE *c = fopen(path, "w");
    MUST(c);
    fprintf(c, "id,mode,count,epoch,vbo\n");
    int id = 0;
    for (int mode = 0; mode < MODE_COUNT; mode++)
        for (int pass = 0; pass < 4; pass++) {
            int count = pass < 2 ? 24 : 234;
            render(mode, count, pass % 2, pass == 1 || pass == 2);
            MUST(fwrite(pixels, 1, sizeof pixels, f) == sizeof pixels);
            fprintf(c, "%d,%d,%d,%d,%d\n", id++, mode, count, pass % 2, pass == 1 || pass == 2);
        }
    int edges[] = {3,  6,   9,   12,  15,  18,  21,  30,  33,  90,  93,   96,
                   99, 102, 120, 222, 234, 255, 258, 384, 510, 768, 1536, 3066};
    for (unsigned j = 0; j < sizeof edges / sizeof edges[0]; ++j) {
        render(OFFSET, edges[j], j % 2, j % 2);
        MUST(fwrite(pixels, 1, sizeof pixels, f) == sizeof pixels);
        fprintf(c, "%d,%d,%d,%d,%d\n", id++, OFFSET, edges[j], j % 2, j % 2);
    }
    MUST(!fclose(f) && !fclose(c));
    printf("%d RGBA draws\n", id);
    return 0;
}
