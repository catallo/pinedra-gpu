// SPDX-License-Identifier: GPL-3.0-only
// Real GLES2 upload timings plus a separate full-texture sampling pass.
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <string.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#define MUST(x)                                                                                              \
    do {                                                                                                     \
        if (!(x)) {                                                                                          \
            fprintf(stderr, "failed at %d: %s, GL=%x EGL=%x\n", __LINE__, #x, glGetError(), eglGetError());  \
            exit(9);                                                                                         \
        }                                                                                                    \
    } while (0)
#define N(a) (sizeof(a) / sizeof(a[0]))
struct fmt {
    GLenum f, t;
    int b;
};
enum { RGBA, L, A, LA, R565, R4444, R5551, BGRA, RGB };
static const struct fmt formats[] = {{GL_RGBA, GL_UNSIGNED_BYTE, 4},
                                     {GL_LUMINANCE, GL_UNSIGNED_BYTE, 1},
                                     {GL_ALPHA, GL_UNSIGNED_BYTE, 1},
                                     {GL_LUMINANCE_ALPHA, GL_UNSIGNED_BYTE, 2},
                                     {GL_RGB, GL_UNSIGNED_SHORT_5_6_5, 2},
                                     {GL_RGBA, GL_UNSIGNED_SHORT_4_4_4_4, 2},
                                     {GL_RGBA, GL_UNSIGNED_SHORT_5_5_5_1, 2},
                                     {GL_BGRA_EXT, GL_UNSIGNED_BYTE, 4},
                                     {GL_RGB, GL_UNSIGNED_BYTE, 3}};
typedef struct {
    const char *name;
    int fmt, w, h, x, y, r, b, pad, image;
} Job;
#define FULL(n, f, w, h) {n, f, w, h, 0, 0, w, h, 0, 0}
#define IMAGE(n, w, h) {n, RGBA, w, h, 0, 0, w, h, 0, 1}

static Job jobs[] = {IMAGE("loading", 1920, 1080),
                     IMAGE("atlas", 2048, 2048),
                     IMAGE("half_atlas", 1024, 2048),
                     IMAGE("icon", 16, 16),
                     IMAGE("page", 256, 128),
                     FULL("screen", RGBA, 640, 480),
                     FULL("screen240", RGBA, 320, 240),
                     FULL("rgba384", RGBA, 384, 240),
                     FULL("indices", RGBA, 96, 240),
                     {"hud", RGBA, 384, 240, 32, 48, 300, 72, 84, 0},
                     {"offset", RGBA, 384, 240, 7, 3, 329, 213, 21, 0},
                     {"odd", RGBA, 325, 237, 0, 0, 325, 237, 0, 0},
                     {"edge", RGBA, 127, 65, 122, 60, 5, 5, 2, 0},
                     {"thin", RGBA, 61, 37, 13, 5, 1, 29, 0, 0},
                     FULL("rgba1", RGBA, 1, 1),
                     FULL("rgb565", R565, 320, 240),
                     FULL("rgb565big", R565, 640, 480),
                     FULL("rgba4444", R4444, 320, 240),
                     FULL("rgba5551", R5551, 320, 240),
                     FULL("luma", L, 384, 240),
                     FULL("alpha", A, 320, 240),
                     FULL("heat", LA, 384, 240),
                     {"odd565", R565, 321, 203, 5, 1, 301, 197, 11, 0},
                     {"oddla", LA, 385, 243, 7, 9, 378, 233, 6, 0},
                     {"oddluma", L, 323, 205, 2, 3, 321, 202, 11, 0},
                     {"smallalpha", A, 23, 23, 3, 4, 7, 2, 9, 0},
                     FULL("bgra", BGRA, 320, 240),
                     {"oddbgra", BGRA, 323, 240, 3, 7, 309, 219, 0, 0},
                     FULL("rgb24", RGB, 320, 240)};
static uint64_t ns(clockid_t which)
{
    struct timespec t;
    clock_gettime(which, &t);
    return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}
enum { S = 256 };
static uint8_t pixels[S * S * 4];
static GLuint program;
static GLint uv;
static const float quad[] = {-1, -1, 1, -1, -1, 1, 1, 1};
static GLuint make(GLenum type, const char *src)
{
    GLuint sh = glCreateShader(type);
    GLint ok;
    glShaderSource(sh, 1, &src, NULL);
    glCompileShader(sh);
    glGetShaderiv(sh, GL_COMPILE_STATUS, &ok);
    MUST(ok);
    return sh;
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
    program = glCreateProgram();
    glAttachShader(program, make(GL_VERTEX_SHADER,
                                 "attribute vec2 pos;uniform vec4 window;varying highp vec2 t;void "
                                 "main(){gl_Position=vec4(pos,0.,1.);t=(pos*.5+.5)*window.zw+window.xy;}"));
    glAttachShader(program,
                   make(GL_FRAGMENT_SHADER, "precision highp float;uniform sampler2D image;varying highp "
                                            "vec2 t;void main(){gl_FragColor=texture2D(image,t);}"));
    glBindAttribLocation(program, 0, "pos");
    glLinkProgram(program);
    GLint ok;
    glGetProgramiv(program, GL_LINK_STATUS, &ok);
    MUST(ok);
    glUseProgram(program);
    uv = glGetUniformLocation(program, "window");
    MUST(uv >= 0);
    glVertexAttribPointer(0, 2, GL_FLOAT, 0, 0, quad);
    glEnableVertexAttribArray(0);
    glDisable(GL_DITHER);
    glDisable(GL_BLEND);
    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    MUST(!glGetError());
}

static void fill(uint8_t *p, size_t n, uint32_t seed)
{
    for (size_t i = 0; i < n; i++) {
        seed = seed * 1664525u + 1013904223u;
        p[i] = seed >> 24;
    }
}

static void apply(const Job *j, const uint8_t *src)
{
    struct fmt f = formats[j->fmt];
    if (j->image)
        glTexImage2D(GL_TEXTURE_2D, 0, f.f, j->w, j->h, 0, f.f, f.t, src);
    else
        glTexSubImage2D(GL_TEXTURE_2D, 0, j->x, j->y, j->r, j->b, f.f, f.t, src);
}

static void verify(FILE *file, const Job *j, int which)
{
    uint32_t a = 2166136261u, b = 0x9e3779b9;
    for (int y = 0; y < j->h; y += S)
        for (int x = 0; x < j->w; x += S) {
            int w = j->w - x < S ? j->w - x : S, h = j->h - y < S ? j->h - y : S;
            glViewport(0, 0, w, h);
            glUniform4f(uv, (float)x / j->w, (float)y / j->h, (float)w / j->w, (float)h / j->h);
            glClearColor(.3, .1, .5, .75);
            glClear(GL_COLOR_BUFFER_BIT);
            glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
            glReadPixels(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
            MUST(!glGetError());
            for (int i = 0; i < w * h * 4; i++) {
                a = (a ^ pixels[i]) * 16777619u;
                b = (b * 33u) ^ pixels[i];
            }
        }
    fprintf(file, "%s,%d,%08x%08x\n", j->name, which, a, b);
    fflush(file);
}

static void cases(const char *dir)
{

    char path[512];
    snprintf(path, sizeof path, "%s/cases.csv", dir);
    FILE *timing = fopen(path, "w");
    MUST(timing);
    snprintf(path, sizeof path, "%s/checks.csv", dir);
    FILE *check = fopen(path, "w");
    MUST(check);
    fprintf(timing, "case,round,bytes,calls,wall_ns,cpu_ns\n");
    fprintf(check, "case,version,rgba\n");
    const char *ext = (const char *)glGetString(GL_EXTENSIONS);
    int bgra = strstr(ext, "GL_EXT_texture_format_BGRA8888") != NULL,
        rows = strstr(ext, "GL_EXT_unpack_subimage") != NULL;
    printf("BGRA=%d unpack=%d\n", bgra, rows);
    int rounds = 7;
    for (unsigned k = 0; k < N(jobs); k++) {
        Job *j = &jobs[k];
        struct fmt f = formats[j->fmt];
        if ((j->pad && !rows) || (j->fmt == BGRA && !bgra)) {
            printf("skip %s\n", j->name);
            continue;
        }
        GLuint tex;
        glGenTextures(1, &tex);
        glBindTexture(GL_TEXTURE_2D, tex);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        int bytes = j->r * j->b * f.b, sz = (j->r + j->pad) * j->b * f.b, initial = j->w * j->h * f.b;
        uint8_t *src = malloc((sz > initial ? sz : initial) + 32);
        MUST(src);
        fill(src, initial, 1234567u + k);
        glTexImage2D(GL_TEXTURE_2D, 0, f.f, j->w, j->h, 0, f.f, f.t, src);
        MUST(!glGetError());
        // Timed calls have no in-flight consumers. Readbacks run only after timing.
        if (j->pad)
            glPixelStorei(GL_UNPACK_ROW_LENGTH_EXT, j->r + j->pad);
        fill(src, sz, 75321 + k);
        apply(j, src);
        glFinish();
        MUST(!glGetError());
        int repeat = 256 * 1024 / bytes;
        repeat = repeat > 80 ? 80 : (repeat < 1 ? 1 : repeat);
        printf("test %s x%d\n", j->name, repeat);
        for (int r = 0; r < rounds; r++) {
            uint64_t t = ns(CLOCK_MONOTONIC), c = ns(CLOCK_THREAD_CPUTIME_ID);
            for (int n = 0; n < repeat; n++) {
                src[0] = (uint8_t)(r + n);
                apply(j, src);
            }
            uint64_t cpu = ns(CLOCK_THREAD_CPUTIME_ID) - c, wall = ns(CLOCK_MONOTONIC) - t;
            MUST(!glGetError());
            fprintf(timing, "%s,%d,%d,%d,%llu,%llu\n", j->name, r, bytes, repeat, (unsigned long long)wall,
                    (unsigned long long)cpu);
        }
        fflush(timing);
        // Reinitialize the region deterministically so different round counts compare.
        fill(src, sz, 1983 + k);
        apply(j, src);
        verify(check, j, 0);
        // Force pending sampling work before the next write. Include preserved borders.
        if (j->w <= 640) {
            glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
            fill(src, sz, 32347 + k);
            apply(j, src);
            verify(check, j, 1);
        }
        if (j->pad)
            glPixelStorei(GL_UNPACK_ROW_LENGTH_EXT, 0);
        glDeleteTextures(1, &tex);
        free(src);
        MUST(!glGetError());
    }
    MUST(!fclose(timing) && !fclose(check));
    puts("TILES PASS");
}

static uint32_t prng = 12345;
static unsigned next(unsigned range)
{
    prng = prng * 1664525u + 1013904223u;
    return (prng >> 8) % range;
}

static void init(GLuint *tex)
{
    glGenTextures(1, tex);
    glBindTexture(GL_TEXTURE_2D, *tex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
}

static void hashlevel(FILE *file, int k, int phase, int l)
{
    int size = 128 >> l;
    glViewport(0, 0, size, size);
    glUniform4f(uv, 0, 0, 1, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    glReadPixels(0, 0, size, size, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    MUST(!glGetError());
    uint32_t a = 2166136261u, b = 0x99;
    for (int i = 0; i < size * size * 4; i++) {
        a = (a ^ pixels[i]) * 16777619u;
        b = (b * 33u) ^ pixels[i];
    }
    fprintf(file, "mip%d_%d,%d,%08x%08x\n", k, phase, l, a, b);
}

static void edge(FILE *file, int k)
{
    GLuint tex;
    char name[40];
    snprintf(name, sizeof name, "rect%d", k);
    Job j = {name, k, 127, 93, 0, 0, 127, 93, 0, 0};
    uint8_t a[128 * 128 * 4 + 64], copybuf[sizeof a];
    struct fmt f = formats[k];
    init(&tex);
    fill(a, sizeof a, 12 + k);
    glTexImage2D(GL_TEXTURE_2D, 0, f.f, j.w, j.h, 0, f.f, f.t, a);
    for (int i = 0; i < 36; i++) {
        j.x = next(18);
        j.y = next(15);
        j.r = i < 20 ? j.w - j.x - (int)next(13) : 1 + (int)next(23);
        j.b = i < 20 ? j.h - j.y - (int)next(14) : 1 + (int)next(18);
        j.pad = next(10);
        size_t n = (j.r + j.pad) * j.b * f.b, off = next(8) * (f.t == GL_UNSIGNED_BYTE ? 1 : 2);
        MUST(off + n <= sizeof a);
        fill(a, n + off, 1983 + k * 255 + i);
        memcpy(copybuf, a, n + off);
        glPixelStorei(GL_UNPACK_ROW_LENGTH_EXT, j.r + j.pad);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        apply(&j, a + off);
        glPixelStorei(GL_UNPACK_ROW_LENGTH_EXT, 0);
        MUST(!memcmp(a, copybuf, n + off));
        verify(file, &j, i);
    }
    glDeleteTextures(1, &tex);
    init(&tex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST_MIPMAP_NEAREST);
    for (int l = 0; l < 8; l++) {
        int side = 128 >> l;
        fill(a, sizeof a, 921 + k * 13 + l);
        glTexImage2D(GL_TEXTURE_2D, l, f.f, side, side, 0, f.f, f.t, a);
    }
    for (int l = 0; l < 8; l++)
        hashlevel(file, k, 0, l);
    for (int l = 0; l < 8; l++) {
        int side = 128 >> l, x = side > 8 ? 3 : 0, y = side > 4 ? 1 : 0;
        fill(a, sizeof a, 251 + k * 13 + l);
        glTexSubImage2D(GL_TEXTURE_2D, l, x, y, side - x, side - y, f.f, f.t, a);
    }
    for (int l = 0; l < 8; l++)
        hashlevel(file, k, 1, l);
    glDeleteTextures(1, &tex);
    MUST(!glGetError());
}

static void stream(FILE *check, FILE *out, Job j, int count)
{
    GLuint tex;
    init(&tex);
    struct fmt f = formats[j.fmt];
    size_t len = j.w * j.h * f.b;
    uint8_t *a = malloc(len * 2);
    MUST(a);
    fill(a, len * 2, 8545);
    glTexImage2D(GL_TEXTURE_2D, 0, f.f, j.w, j.h, 0, f.f, f.t, a);
    glViewport(0, 0, S, S);
    glUniform4f(uv, 0, 0, 1, 1);
    glFinish();
    for (int i = -5; i < count; i++) {
        uint64_t t = ns(CLOCK_MONOTONIC), c = ns(CLOCK_THREAD_CPUTIME_ID);
        apply(&j, a + len * (i & 1));
        glClear(GL_COLOR_BUFFER_BIT);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        glFinish();
        uint64_t u = ns(CLOCK_THREAD_CPUTIME_ID) - c, w = ns(CLOCK_MONOTONIC) - t;
        MUST(!glGetError());
        if (i >= 0)
            fprintf(out, "%s,%d,%llu,%llu\n", j.name, i, (unsigned long long)w, (unsigned long long)u);
    }
    verify(check, &j, 2);
    glDeleteTextures(1, &tex);
    free(a);
}

static void stress(const char *dir)
{

    char path[512];
    snprintf(path, sizeof path, "%s/stream.csv", dir);
    FILE *out = fopen(path, "w");
    MUST(out);
    snprintf(path, sizeof path, "%s/stress.csv", dir);
    FILE *check = fopen(path, "w");
    MUST(check);
    fprintf(check, "case,version,rgba\n");
    fprintf(out, "case,frame,wall_ns,cpu_ns\n");
    for (int k = 0; k <= BGRA; k++) {
        edge(check, k);
        printf("edge %d ok\n", k);
    }
    Job tasks[] = {FULL("rgba", RGBA, 640, 480), FULL("565", R565, 640, 480), FULL("alpha", A, 320, 240),
                   FULL("la", LA, 384, 240)};
    for (unsigned i = 0; i < N(tasks); i++)
        stream(check, out, tasks[i], 60);
    MUST(!fclose(out) && !fclose(check));
    puts("STRESS PASS");
}

int main(int argc, char **argv)
{
    if (argc != 3 || (strcmp(argv[2], "cases") && strcmp(argv[2], "stress"))) {
        fprintf(stderr, "Usage: uploads OUT_DIR cases|stress\n");
        return 2;
    }
    setvbuf(stdout, NULL, _IOLBF, 0);
    setup();
    if (!strcmp(argv[2], "cases"))
        cases(argv[1]);
    else {
        const char *ext = (const char *)glGetString(GL_EXTENSIONS);
        MUST(ext && strstr(ext, "GL_EXT_texture_format_BGRA8888") && strstr(ext, "GL_EXT_unpack_subimage"));
        stress(argv[1]);
    }
    return 0;
}
