// SPDX-License-Identifier: GPL-3.0-only
/* Small GLES2 scenes, one or more for each part of the ES2 driver: scenes OUT_DIR [NAME]. Writes OUT_DIR/NAME.rgba for
 * each scene (160 x 120 pixels, 4 bytes each, bottom row first) and prints the renderer to stderr. Run with each
 * driver and compare with compare.py. */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
enum { W = 160, H = 120 };
static const char *VS = "attribute vec4 p; attribute vec4 a; varying vec4 v; uniform mat4 m; void main() { gl_Position "
                        "= m * p; v = a; gl_PointSize = 9.0; }";
static GLuint shader(GLenum t, const char *s)
{
    GLuint h = glCreateShader(t);
    GLint ok;
    char l[999];
    glShaderSource(h, 1, &s, 0);
    glCompileShader(h);
    glGetShaderiv(h, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        glGetShaderInfoLog(h, 999, 0, l);
        printf("shader: %s\n%s\n", l, s);
        exit(1);
    }
    return h;
}
static const float I[16] = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
static GLuint prog(const char *fs)
{
    char b[4096];
    const char *l = *fs == '#' ? strchr(fs, '\n') + 1 : fs;
    snprintf(b, sizeof b, "%.*sprecision highp float; varying vec4 v; %s", (int)(l - fs), fs, l);
    GLuint p = glCreateProgram();
    GLint ok;
    glAttachShader(p, shader(GL_VERTEX_SHADER, VS));
    glAttachShader(p, shader(GL_FRAGMENT_SHADER, b));
    glBindAttribLocation(p, 0, "p");
    glBindAttribLocation(p, 1, "a");
    glLinkProgram(p);
    glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) {
        char l[999];
        glGetProgramInfoLog(p, 999, 0, l);
        printf("link: %s\n", l);
        exit(1);
    }
    glUseProgram(p);
    glUniformMatrix4fv(glGetUniformLocation(p, "m"), 1, 0, I);
    return p;
}
/* BUFFERS=1: the arrays given to arr() go into buffer objects at each draw, which the driver may take for vertex
 * programs on the GPU (PND_ES2_VERTS=2) */
static struct {
    const float *p;
    int n;
} given[2];
static void draw_arrays(GLenum mode, GLint first, GLsizei count)
{
    GLuint b[2];
    if (!given[0].p || !getenv("BUFFERS")) {
        glDrawArrays(mode, first, count);
        return;
    }
    glGenBuffers(2, b);
    for (int k = 0; k < 2; k++) {
        glBindBuffer(GL_ARRAY_BUFFER, b[k]);
        glBufferData(GL_ARRAY_BUFFER, (first + count) * given[k].n * 4, given[k].p, GL_STATIC_DRAW);
        glVertexAttribPointer(k, given[k].n, GL_FLOAT, 0, 0, 0);
    }
    glBindBuffer(GL_ARRAY_BUFFER, 0);
    glDrawArrays(mode, first, count);
    for (int k = 0; k < 2; k++)
        glVertexAttribPointer(k, given[k].n, GL_FLOAT, 0, 0, given[k].p);
    glDeleteBuffers(2, b);
}
static void arr(const float *p, int np, const float *a, int na)
{
    given[0].p = p;
    given[0].n = np;
    given[1].p = a;
    given[1].n = na;
    glVertexAttribPointer(0, np, GL_FLOAT, 0, 0, p);
    glVertexAttribPointer(1, na, GL_FLOAT, 0, 0, a);
    glEnableVertexAttribArray(0);
    glEnableVertexAttribArray(1);
}
static float shift; /* moves quads off positions where a pixel lies exactly between two texels */
static void quad(float x0, float y0, float x1, float y1, float z, float s, float t)
{
    x0 += shift;
    x1 += shift;
    y0 += shift;
    y1 += shift;
    const float p[] = {x0, y0, z, x1, y0, z, x0, y1, z, x1, y1, z}, a[] = {0, 0, s, 0, 0, t, s, t};
    arr(p, 3, a, 2);
    draw_arrays(GL_TRIANGLE_STRIP, 0, 4);
}
static GLuint tex(int w, int h, GLenum f, GLenum t, int filter, int wrap, int seed)
{
    GLuint n;
    int bpp = t != GL_UNSIGNED_BYTE ? 2 : f == GL_RGBA ? 4 : f == GL_RGB ? 3 : f == GL_LUMINANCE_ALPHA ? 2 : 1;
    unsigned char *d = malloc(w * h * bpp);
    unsigned r = seed * 7919 + 1;
    for (int i = 0; i < w * h * bpp; i++) {
        r = r * 1103515245 + 12345;
        int x = i / bpp % w, y = i / bpp / w;
        d[i] = filter & 4 ? (r >> 16 & 255) : (x * 255 / w) ^ (i % bpp * 60 + y * 200 / h) ^ ((x / 4 + y / 4) & 1) * 96;
    }
    glGenTextures(1, &n);
    glBindTexture(GL_TEXTURE_2D, n);
    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    glTexImage2D(GL_TEXTURE_2D, 0, f, w, h, 0, f, t, d);
    free(d);
    int l = filter & 1;
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, l ? GL_LINEAR : GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER,
                    filter & 2 ? (l ? GL_LINEAR_MIPMAP_LINEAR : GL_NEAREST_MIPMAP_NEAREST)
                    : l        ? GL_LINEAR
                               : GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, wrap);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, wrap);
    if (filter & 2)
        glGenerateMipmap(GL_TEXTURE_2D);
    return n;
}
static const float T3[] = {-.9, -.8, .8, -.6, -.1, .9}, C3[] = {1, 0, 0, 1, 0, 1, 0, .5, 0, 0, 1, 1};
#define TEXFS "uniform sampler2D s; void main() { gl_FragColor = texture2D(s, v.xy); }"

static void s_clear(void)
{
    glClearColor(.2, .4, .6, .8);
    glClear(GL_COLOR_BUFFER_BIT);
    glEnable(GL_SCISSOR_TEST);
    glScissor(20, 10, 50, 37);
    glClearColor(1, .5, 0, 0);
    glClear(GL_COLOR_BUFFER_BIT);
    glColorMask(0, 1, 0, 1);
    glScissor(40, 20, 90, 60);
    glClearColor(0, 1, 1, 1);
    glClear(GL_COLOR_BUFFER_BIT);
}
static void s_flat(void)
{
    prog("uniform vec4 c; void main() { gl_FragColor = c; }");
    GLint p;
    glGetIntegerv(GL_CURRENT_PROGRAM, &p);
    glUniform4f(glGetUniformLocation(p, "c"), .3, .7, .1, 1);
    arr(T3, 2, C3, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
    glUniform4f(glGetUniformLocation(p, "c"), .9, .1, .8, .5);
    quad(-.2, -.2, .3, .5, 0, 1, 1);
}
static void s_smooth(void)
{
    prog("void main() { gl_FragColor = v; }");
    arr(T3, 2, C3, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
}
static void s_persp(void)
{
    GLuint p = prog("void main() { gl_FragColor = vec4(fract(v.xy * 8.0), 0.0, 1.0); }");
    const float m[16] = {1.2, 0, 0, 0, 0, .6, .8, .8, 0, 0, 1, 1, 0, 0, .9, 1.1};
    glUniformMatrix4fv(glGetUniformLocation(p, "m"), 1, 0, m);
    quad(-1, -1, 1, 1, 0, 1, 1);
}
static void s_clip(void)
{
    GLuint p = prog("void main() { gl_FragColor = v; }");
    const float m[16] = {3, 0, 0, 0, 0, 3, 2, 2, 0, 0, 1, 1, .5, 0, .5, 1};
    glUniformMatrix4fv(glGetUniformLocation(p, "m"), 1, 0, m);
    arr(T3, 2, C3, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
}
static void s_strip_fan(void)
{
    prog("void main() { gl_FragColor = v; }");
    float p[40], a[80];
    for (int i = 0; i < 20; i++) {
        p[2 * i] = -.9 + i * .09;
        p[2 * i + 1] = i & 1 ? .2 : .8;
        for (int k = 0; k < 4; k++)
            a[4 * i + k] = (i * (k + 3) % 7) / 6.;
    }
    arr(p, 2, a, 4);
    draw_arrays(GL_TRIANGLE_STRIP, 0, 20);
    for (int i = 1; i < 20; i++) {
        p[2 * i] = .5 * cos(i * .33);
        p[2 * i + 1] = -.5 + .4 * sin(i * .33);
    }
    p[0] = 0;
    p[1] = -.5;
    draw_arrays(GL_TRIANGLE_FAN, 0, 20);
}
static void s_indexed(void)
{
    prog("void main() { gl_FragColor = v; }");
    float p[200], a[400];
    GLushort ix[600];
    int n = 0;
    GLuint b[3];
    for (int i = 0; i < 100; i++) {
        p[2 * i] = -.9 + i % 10 * .2;
        p[2 * i + 1] = -.9 + i / 10 * .2;
        for (int k = 0; k < 4; k++)
            a[4 * i + k] = (i * (2 * k + 3) % 11) / 10.;
    }
    for (int y = 0; y < 9; y++)
        for (int x = y & 1; x < 9; x += 2) {
            int i = y * 10 + x;
            GLushort q[] = {i, i + 1, i + 11, i, i + 11, i + 10};
            memcpy(ix + n, q, 12);
            n += 6;
        }
    glGenBuffers(3, b);
    glBindBuffer(GL_ARRAY_BUFFER, b[0]);
    glBufferData(GL_ARRAY_BUFFER, sizeof p, p, GL_STATIC_DRAW);
    glVertexAttribPointer(0, 2, GL_FLOAT, 0, 0, 0);
    glBindBuffer(GL_ARRAY_BUFFER, b[1]);
    glBufferData(GL_ARRAY_BUFFER, sizeof a, a, GL_STATIC_DRAW);
    glVertexAttribPointer(1, 4, GL_FLOAT, 0, 0, 0);
    glBindBuffer(GL_ARRAY_BUFFER, 0);
    glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, b[2]);
    glBufferData(GL_ELEMENT_ARRAY_BUFFER, n * 2, ix, GL_STATIC_DRAW);
    glEnableVertexAttribArray(0);
    glEnableVertexAttribArray(1);
    glDrawElements(GL_TRIANGLES, n, GL_UNSIGNED_SHORT, 0);
    glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, 0);
}
static void s_lines_points(void)
{
    prog("void main() { gl_FragColor = v; }");
    arr(T3, 2, C3, 4);
    glLineWidth(3);
    draw_arrays(GL_LINE_LOOP, 0, 3);
    draw_arrays(GL_POINTS, 0, 3);
}
static void s_lines_thin(void)
{
    prog("void main() { gl_FragColor = v; }");
    arr(T3, 2, C3, 4);
    draw_arrays(GL_LINE_LOOP, 0, 3);
    const float p[] = {-.9, .5, .9, .45, .3, -.9, .33, .9};
    arr(p, 2, C3, 4);
    draw_arrays(GL_LINES, 0, 2);
    draw_arrays(GL_LINE_STRIP, 2, 1);
    arr(p + 4, 2, C3, 4);
    draw_arrays(GL_LINES, 0, 2);
}
static void s_pointcoord(void)
{
    prog("void main() { gl_FragColor = vec4(gl_PointCoord, 0.5, 1.0); }");
    arr(T3, 2, C3, 4);
    draw_arrays(GL_POINTS, 0, 3);
}
static void s_tex_nearest(void)
{
    prog(TEXFS);
    tex(32, 32, GL_RGBA, GL_UNSIGNED_BYTE, 0, GL_REPEAT, 1);
    quad(-.9, -.9, .9, .9, 0, 2, 3);
}
static void s_tex_linear(void)
{
    prog(TEXFS);
    tex(32, 16, GL_RGBA, GL_UNSIGNED_BYTE, 1, GL_MIRRORED_REPEAT, 1);
    quad(-.9, -.9, .9, .9, 0, 2, 3);
}
static void s_tex_mip(void)
{
    GLuint p = prog(TEXFS);
    const float m[16] = {1.2, 0, 0, 0, 0, .6, .8, .8, 0, 0, 1, 1, 0, 0, .9, 1.1};
    glUniformMatrix4fv(glGetUniformLocation(p, "m"), 1, 0, m);
    tex(64, 64, GL_RGB, GL_UNSIGNED_BYTE, 3, GL_REPEAT, 1);
    quad(-1, -1, 1, 1, 0, 6, 6);
}
static void s_tex_formats(void)
{
    prog(TEXFS);
    const struct {
        GLenum f, t;
    } F[] = {{GL_RGB, GL_UNSIGNED_BYTE},
             {GL_RGB, GL_UNSIGNED_SHORT_5_6_5},
             {GL_RGBA, GL_UNSIGNED_SHORT_5_5_5_1},
             {GL_RGBA, GL_UNSIGNED_SHORT_4_4_4_4},
             {GL_LUMINANCE, GL_UNSIGNED_BYTE},
             {GL_ALPHA, GL_UNSIGNED_BYTE},
             {GL_LUMINANCE_ALPHA, GL_UNSIGNED_BYTE},
             {GL_RGBA, GL_UNSIGNED_BYTE}};
    for (int i = 0; i < 8; i++) {
        tex(32, 32, F[i].f, F[i].t, 0, GL_CLAMP_TO_EDGE, i);
        float x = -.95 + i % 4 * .48, y = -.9 + i / 4 * .9;
        quad(x, y, x + .45, y + .8, 0, 1, 1);
    }
}
static void s_tex_npot(void)
{
    prog(TEXFS);
    tex(37, 21, GL_RGBA, GL_UNSIGNED_BYTE, 1, GL_CLAMP_TO_EDGE, 3);
    quad(-.9, -.9, .9, .9, 0, 1.2, 1.1);
}
static void s_tex_npot_repeat(void)
{
    prog(TEXFS);
    tex(37, 21, GL_RGBA, GL_UNSIGNED_BYTE, 0, GL_REPEAT, 3);
    quad(-.9, -.9, 0, .9, 0, 1.7, 2.3);
    tex(37, 21, GL_RGBA, GL_UNSIGNED_BYTE, 0, GL_MIRRORED_REPEAT, 3);
    quad(0, -.9, .9, .9, 0, 2.7, 2.3);
}
static void s_subimage(void)
{
    prog(TEXFS);
    tex(32, 32, GL_RGBA, GL_UNSIGNED_BYTE, 0, GL_CLAMP_TO_EDGE, 1);
    quad(-.9, -.9, 0, .9, 0, 1, 1);
    unsigned d[64];
    for (int i = 0; i < 64; i++)
        d[i] = 0xFF00FFFFu - i * 3;
    glTexSubImage2D(GL_TEXTURE_2D, 0, 5, 9, 8, 8, GL_RGBA, GL_UNSIGNED_BYTE, d);
    quad(0, -.9, .9, .9, 0, 1, 1);
}
static void s_cube(void)
{
    prog("uniform samplerCube s; void main() { gl_FragColor = textureCube(s, v.xyz); }");
    GLuint t;
    glGenTextures(1, &t);
    glBindTexture(GL_TEXTURE_CUBE_MAP, t);
    unsigned char d[16 * 16 * 4];
    for (int f = 0; f < 6; f++) {
        for (int i = 0; i < 256; i++) {
            d[4 * i] = f * 40 + 20;
            d[4 * i + 1] = i % 16 * 16;
            d[4 * i + 2] = i / 16 * 16;
            d[4 * i + 3] = 255;
        }
        glTexImage2D(GL_TEXTURE_CUBE_MAP_POSITIVE_X + f, 0, GL_RGBA, 16, 16, 0, GL_RGBA, GL_UNSIGNED_BYTE, d);
    }
    glTexParameteri(GL_TEXTURE_CUBE_MAP, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_CUBE_MAP, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    const float p[] = {-.95, -.9, 0, -.9, -.95, .9, 0, .9, 0, -.9, .95, -.9, 0, .9, .95, .9},
                a[] = {-1.5, -1.3, 1.1,  1.5,  -1.3, .8,  -1.4, 1.6,  .9,  1.2,  1.7,  1,
                       1.5,  1.3,  -1.1, -1.5, 1.3,  -.8, 1.4,  -1.6, -.9, -1.2, -1.7, -1};
    arr(p, 2, a, 3);
    draw_arrays(GL_TRIANGLE_STRIP, 0, 4);
    draw_arrays(GL_TRIANGLE_STRIP, 4, 4);
}
static void s_bias(void)
{
    prog("uniform sampler2D s; void main() { gl_FragColor = texture2D(s, v.xy, v.x * 1.5); }");
    tex(128, 128, GL_RGBA, GL_UNSIGNED_BYTE, 3, GL_REPEAT, 1);
    quad(-.9, -.9, .9, .9, 0, 2, 2);
}
static void s_two_tex(void)
{
    GLuint p =
        prog("uniform sampler2D s, t; void main() { gl_FragColor = texture2D(s, v.xy) * texture2D(t, v.yx * 2.0); }");
    glActiveTexture(GL_TEXTURE3);
    tex(16, 16, GL_RGB, GL_UNSIGNED_BYTE, 1, GL_REPEAT, 5);
    glActiveTexture(GL_TEXTURE0);
    tex(32, 32, GL_RGBA, GL_UNSIGNED_BYTE, 1, GL_REPEAT, 1);
    glUniform1i(glGetUniformLocation(p, "t"), 3);
    quad(-.9, -.9, .9, .9, 0, 1, 1);
}
static void s_blend(void)
{
    prog("void main() { gl_FragColor = v; }");
    static const GLenum F[] = {GL_ZERO,
                               GL_ONE,
                               GL_SRC_COLOR,
                               GL_ONE_MINUS_SRC_COLOR,
                               GL_DST_COLOR,
                               GL_ONE_MINUS_DST_COLOR,
                               GL_SRC_ALPHA,
                               GL_ONE_MINUS_SRC_ALPHA,
                               GL_DST_ALPHA,
                               GL_ONE_MINUS_DST_ALPHA,
                               GL_CONSTANT_COLOR,
                               GL_ONE_MINUS_CONSTANT_COLOR,
                               GL_CONSTANT_ALPHA,
                               GL_ONE_MINUS_CONSTANT_ALPHA,
                               GL_SRC_ALPHA_SATURATE},
                        E[] = {GL_FUNC_ADD, GL_FUNC_SUBTRACT, GL_FUNC_REVERSE_SUBTRACT};
    glClearColor(.3, .6, .2, .5);
    glClear(GL_COLOR_BUFFER_BIT);
    glEnable(GL_BLEND);
    glBlendColor(.2, .5, .9, .4);
    for (int i = 0; i < 48; i++) {
        float x = -.98 + i % 8 * .245, y = -.98 + i / 8 * .33;
        const float p[] = {x, y, x + .23, y, x, y + .3, x + .23, y + .3},
                    a[] = {1, 0, .2, .9, 0, 1, .5, .3, .4, .2, 1, 0, .9, .8, .7, 1};
        glBlendFuncSeparate(F[i % 15], F[(i * 4 + 2) % 14], F[(i * 2 + 5) % 15], F[(i * 7 + 1) % 14]);
        glBlendEquationSeparate(E[i % 3], E[i / 3 % 3]);
        arr(p, 2, a, 4);
        draw_arrays(GL_TRIANGLE_STRIP, 0, 4);
    }
}
static void s_scissor_clipped(void)
{
    prog("void main() { gl_FragColor = v; }");
    const float p[] = {-1.5, -1, 1.5, -.8, 0, 1.7};
    arr(p, 2, C3, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
    glEnable(GL_SCISSOR_TEST);
    glScissor(40, 30, 60, 70);
    glEnable(GL_CULL_FACE);
    glCullFace(GL_FRONT);
    draw_arrays(GL_TRIANGLES, 0, 3);
    glCullFace(GL_BACK);
    prog("void main() { gl_FragColor = v.gbra; }");
    arr(p, 2, C3, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
}
/* triangles across the sides of a viewport inside the target: a little, far, and so far that they are clipped */
static void s_viewport_sides(void)
{
    glViewport(21, 17, 90, 70);
    prog("void main() { gl_FragColor = v * vec4(.3, .5, .9, 1.0); }");
    const float big[] = {-9, -9, 9, -9, 0, 12}, one[12] = {1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1};
    arr(big, 2, one, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
    prog(TEXFS);
    tex(32, 32, GL_RGBA, GL_UNSIGNED_BYTE, 0, GL_CLAMP_TO_EDGE, 1);
    quad(-1.2, -.3, -.8, .2, 0, 1, 1);
    quad(.7, -.4, 1.6, .1, 0, 1, 1);
    quad(-.4, .8, .1, 1.3, 0, 1, 1);
    quad(-.2, -2.5, .3, -.7, 0, 1, 1);
    quad(1.1, .3, 1.5, .6, 0, 1, 1);
    GLuint p = prog("void main() { gl_FragColor = v; }");
    const float m[16] = {1.5, 0, 0, .4, 0, 1.3, .5, .3, 0, 0, 1, 0, 0, 0, .1, 1};
    glUniformMatrix4fv(glGetUniformLocation(p, "m"), 1, 0, m);
    arr(T3, 2, C3, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
    draw_arrays(GL_LINE_LOOP, 0, 3);
    draw_arrays(GL_POINTS, 0, 3);
    glViewport(0, 0, W, H);
}
/* OpenGL ES 1.1's user clip plane (glClipPlanef, as Neverball's reflections use it), in a context of its own:
 * triangles inside, beyond and across the plane, one of them with w of 2. ES 1.1's calls through eglGetProcAddress */
static void s_es1_clip_plane(void)
{
    void (*clip)(GLenum, const float *) = (void (*)(GLenum, const float *))eglGetProcAddress("glClipPlanef");
    void (*vp)(GLint, GLenum, GLsizei, const void *) =
        (void (*)(GLint, GLenum, GLsizei, const void *))eglGetProcAddress("glVertexPointer");
    void (*cp)(GLint, GLenum, GLsizei, const void *) =
        (void (*)(GLint, GLenum, GLsizei, const void *))eglGetProcAddress("glColorPointer");
    void (*ecs)(GLenum) = (void (*)(GLenum))eglGetProcAddress("glEnableClientState");
    const float plane[4] = {1, -.5f, 0, .1f};
    clip(0x3000 /* GL_CLIP_PLANE0 */, plane);
    glEnable(0x3000);
    const float p[] = {-.9f, -.9f, 0, 1,   .9f, -.8f, 0, 1,    0, .9f, 0, 1,        /* across */
                       -.9f, .2f, 0, 1,    -.5f, .9f, 0, 1,    -.8f, .9f, 0, 1,     /* beyond */
                       .5f, -.9f, 0, 1,    .9f, -.9f, 0, 1,    .9f, -.4f, 0, 1,     /* inside */
                       -1.2f, -1.6f, .2f, 2, 1.6f, 1.4f, .2f, 2, -1.4f, 1.6f, .2f, 2}; /* across, w 2 */
    const float col[] = {1, 0, 0, 1, 0, 1, 0, 1, 0, 0, 1, 1, 1, 1, 0, 1, 1, 1, 0, 1, 1, 1, 0, 1,
                         0, 1, 1, 1, 0, 1, 1, 1, 0, 1, 1, 1, .5f, .5f, 1, 1, 1, .5f, .5f, 1, .5f, 1, .5f, 1};
    vp(4, GL_FLOAT, 0, p);
    cp(4, GL_FLOAT, 0, col);
    ecs(0x8074 /* GL_VERTEX_ARRAY */);
    ecs(0x8076 /* GL_COLOR_ARRAY */);
    draw_arrays(GL_TRIANGLES, 0, 9);
    glEnable(GL_BLEND);
    glBlendFunc(GL_ONE, GL_ONE);
    draw_arrays(GL_TRIANGLES, 9, 3);
}
static void s_mask(void)
{
    prog("void main() { gl_FragColor = v; }");
    glClearColor(.3, .6, .2, .5);
    glClear(GL_COLOR_BUFFER_BIT);
    glColorMask(1, 0, 1, 0);
    arr(T3, 2, C3, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
}
static void s_depth(void)
{
    GLuint p = prog("uniform vec4 c; void main() { gl_FragColor = c; }");
    glEnable(GL_DEPTH_TEST);
    static const GLenum F[] = {GL_LESS, GL_GREATER, GL_LEQUAL, GL_EQUAL, GL_NOTEQUAL, GL_ALWAYS, GL_NEVER, GL_GEQUAL};
    for (int i = 0; i < 8; i++) {
        float x = -.98 + i % 4 * .49, y = -.98 + i / 4;
        glDepthFunc(GL_ALWAYS);
        glUniform4f(glGetUniformLocation(p, "c"), .2, .2, .9, 1);
        quad(x, y, x + .4, y + .7, 0, 1, 1);
        glDepthFunc(F[i]);
        glUniform4f(glGetUniformLocation(p, "c"), 1, .5, .1, 1);
        const float q[] = {x + .1, y + .1, -.4, x + .46, y + .1, .4, x + .1, y + .8, 0};
        arr(q, 3, C3, 4);
        draw_arrays(GL_TRIANGLES, 0, 3);
        quad(x, y + .5, x + .3, y + .6, 0, 1, 1);
    }
}
static void s_depth_range(void)
{
    GLuint p = prog("uniform vec4 c; void main() { gl_FragColor = c; }");
    glEnable(GL_DEPTH_TEST);
    glDepthRangef(.5, .9);
    glUniform4f(glGetUniformLocation(p, "c"), 0, 1, 0, 1);
    quad(-.8, -.8, .4, .4, -.5, 1, 1);
    glDepthRangef(.8, .2);
    glUniform4f(glGetUniformLocation(p, "c"), 1, 0, 0, 1);
    const float q[] = {-.3, -.9, -1, .9, -.5, 1, -.2, .9, .3};
    arr(q, 3, C3, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
    glClearDepthf(.45);
    glEnable(GL_SCISSOR_TEST);
    glScissor(60, 50, 60, 60);
    glClear(GL_DEPTH_BUFFER_BIT);
    glDepthRangef(0, 1);
    glUniform4f(glGetUniformLocation(p, "c"), 1, 1, 0, 1);
    glDisable(GL_SCISSOR_TEST);
    quad(-1, -1, 1, 1, 0, 1, 1);
}
static void s_offset(void)
{
    GLuint p = prog("uniform vec4 c; void main() { gl_FragColor = c; }");
    glEnable(GL_DEPTH_TEST);
    for (int i = 0; i < 6; i++) {
        float x = -.95 + i * .32;
        const float q[] = {x, -.9, -.5, x + .3, -.9, .5, x, .9, .2, x + .3, .9, .7};
        glDisable(GL_POLYGON_OFFSET_FILL);
        glUniform4f(glGetUniformLocation(p, "c"), .1, .3, .9, 1);
        arr(q, 3, C3, 2);
        draw_arrays(GL_TRIANGLE_STRIP, 0, 4);
        glEnable(GL_POLYGON_OFFSET_FILL);
        glPolygonOffset(i % 3 - 1, i / 3 ? -4 : 4);
        glUniform4f(glGetUniformLocation(p, "c"), .9, .6, .1, 1);
        draw_arrays(GL_TRIANGLE_STRIP, 0, 4);
    }
}
static void s_stencil(void)
{
    GLuint p = prog("uniform vec4 c; void main() { gl_FragColor = c; }");
    GLint u = glGetUniformLocation(p, "c");
    static const GLenum O[] = {GL_KEEP, GL_ZERO, GL_REPLACE, GL_INCR, GL_DECR, GL_INVERT, GL_INCR_WRAP, GL_DECR_WRAP},
                        F[] = {GL_NEVER, GL_LESS, GL_LEQUAL, GL_GREATER, GL_GEQUAL, GL_EQUAL, GL_NOTEQUAL, GL_ALWAYS};
    glEnable(GL_STENCIL_TEST);
    glClearStencil(1);
    glClear(GL_STENCIL_BUFFER_BIT);
    for (int i = 0; i < 8; i++) {
        float x = -.98 + i * .245;
        glStencilFunc(GL_ALWAYS, 5, 255);
        glStencilOp(O[i], O[i], O[i]);
        glUniform4f(u, .1, .1, .4, 1);
        quad(x, -.9, x + .2, .5, 0, 1, 1);
        quad(x, -.5, x + .2, .9, 0, 1, 1);
        glStencilOp(GL_KEEP, GL_KEEP, GL_KEEP);
        for (int k = 0; k < 8; k++) {
            glStencilFunc(F[k], k & 1 ? 2 : 5, i & 1 ? 255 : 3);
            glUniform4f(u, k / 8., 1 - k / 8., .5, 1);
            float y = -.95 + k * .24;
            quad(x, y, x + .1 + .012 * k, y + .2, 0, 1, 1);
        }
    }
}
static void s_stencil_two(void)
{
    GLuint p = prog("uniform vec4 c; void main() { gl_FragColor = c; }");
    GLint u = glGetUniformLocation(p, "c");
    glEnable(GL_STENCIL_TEST);
    glEnable(GL_DEPTH_TEST);
    glUniform4f(u, 0, 0, .5, 1);
    quad(-.5, -1, .5, 1, 0, 1, 1);
    glStencilFuncSeparate(GL_FRONT, GL_ALWAYS, 7, 255);
    glStencilFuncSeparate(GL_BACK, GL_ALWAYS, 9, 255);
    glStencilOpSeparate(GL_FRONT, GL_KEEP, GL_INCR, GL_REPLACE);
    glStencilOpSeparate(GL_BACK, GL_KEEP, GL_DECR_WRAP, GL_REPLACE);
    glStencilMaskSeparate(GL_BACK, 0xF);
    quad(-.9, -.8, 0, .8, .5, 1, 1);
    quad(.9, -.8, .1, .8, .5, 1, 1);
    glDisable(GL_DEPTH_TEST);
    glStencilOp(GL_KEEP, GL_KEEP, GL_KEEP);
    for (int k = 0; k < 16; k++) {
        glStencilFunc(GL_EQUAL, k, 15);
        glUniform4f(u, k / 15., 1 - k / 15., k & 1, 1);
        quad(-1, -1, 1, 1, 0, 1, 1);
    }
}
static void s_cull(void)
{
    prog("void main() { gl_FragColor = gl_FrontFacing ? v : vec4(1.0) - v; }");
    static const GLenum M[] = {GL_BACK, GL_FRONT, GL_FRONT_AND_BACK};
    for (int i = 0; i < 8; i++) {
        float x = -.95 + i % 4 * .48, y = i / 4 - .95;
        if (i % 4) {
            glEnable(GL_CULL_FACE);
            glCullFace(M[i % 4 - 1]);
        } else
            glDisable(GL_CULL_FACE);
        glFrontFace(i / 4 ? GL_CW : GL_CCW);
        const float p[] = {x, y, x + .4, y, x, y + .4, x, y + .45, x, y + .85, x + .4, y + .45},
                    a[] = {1, .2, .3, 1, 1, .2, .3, 1, 1, .2, .3, 1, 1, .2, .3, 1, 1, .2, .3, 1, 1, .2, .3, 1};
        arr(p, 2, a, 4);
        draw_arrays(GL_TRIANGLES, 0, 6);
    }
}
static void s_fragcoord(void)
{
    prog("void main() { gl_FragColor = vec4(fract(gl_FragCoord.xy / 16.0), gl_FragCoord.z, gl_FragCoord.w); }");
    const float p[] = {-.9, -.8, -.5, 1, 1.6, -1.2, .4, 2, -.1, 1.2, .9, 1.4};
    arr(p, 4, C3, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
}
static void s_discard(void)
{
    prog("void main() { if (fract(v.x * 5.0) > 0.5) discard; gl_FragColor = vec4(v.xy, 1.0, 1.0); }");
    glEnable(GL_DEPTH_TEST);
    quad(-.9, -.9, .9, .9, 0, 1, 1);
    prog("void main() { gl_FragColor = vec4(1.0, v.xy, 1.0); }");
    quad(-.5, -.5, 1, 1, .5, 1, 1);
}
static void s_branch_loop(void)
{
    GLuint p = prog("uniform float k[6]; uniform bool b; void main() { vec4 c = vec4(0.0); for (int i = 0; i < 6; i++) "
                    "{ if (v.x * 6.0 > float(i)) c += vec4(k[i], 0.1, k[5 - i], 0.2); else c.y += 0.05; } if (b && v.y "
                    "> 0.5) c = c.zyxw; gl_FragColor = c; }");
    const float k[] = {.1, .2, .05, .3, .15, .02};
    glUniform1fv(glGetUniformLocation(p, "k"), 6, k);
    glUniform1i(glGetUniformLocation(p, "b"), 1);
    quad(-.9, -.9, .9, .9, 0, 1, 1);
}
/* loops whose number of rounds is a uniform: written out for a few of its values, a loop for the others */
static void s_loop_rounds(void)
{
    static const float N[] = {0, 1, 5, 2.5, 5, 32, 3, 7, 40, 1, 12, -2};
    GLuint p = prog("uniform float n, most; void main() { float d = fract(v.x * 0.37 + v.y * 0.11), e = 0.0; for (float i "
                    "= 0.0; i < n; i += 1.0) { d = fract(d + 0.37); if (i >= most) break; e += d * 0.1; } for (float j = "
                    "0.0; j < 3.0; j += 1.0) { if (d > 0.5) e += 0.1 * j; else d += 0.2; } gl_FragColor = vec4(d, e, "
                    "e * 0.3, 1.0); }");
    for (int i = 0; i < 12; i++) {
        const float x = -.95 + i % 4 * .48, y = -.95 + i / 4 * .64;
        glUniform1f(glGetUniformLocation(p, "n"), N[i]);
        glUniform1f(glGetUniformLocation(p, "most"), i & 1 ? 100 : 4);
        quad(x, y, x + .44, y + .6, 0, 1, 1);
    }
}
/* branches, loops and breaks in the vertex shader, each vertex its own way through them */
static void s_vertex_flow(void)
{
    enum { X = 24, Y = 16 };
    static float p[Y * (X - 1) * 6][2], a[Y * (X - 1) * 6][4];
    const char *const usual = VS;
    VS = "attribute vec4 p; attribute vec4 a; varying vec4 v; uniform mat4 m; uniform float k; void main() { gl_Position "
         "= m * p; float s = 0.0, t = a.y, n = floor(a.x * 9.0); vec2 q = vec2(0.0); for (float i = 0.0; i < k; i += "
         "1.0) { if (i >= n) break; if (fract(i * 0.5) < 0.25) s += 0.1; else { t = fract(t * 1.5 + 0.1); if (t > 0.8) "
         "{ q.x = 1.0; break; } q.y += t * 0.1; } } if (a.z > 0.5) { if (a.x > 0.5) s = 1.0 - s; else t *= 0.5; } else "
         "gl_Position.x += 0.01; for (float j = 0.0; j < k - 8.0; j += 1.0) s *= 0.95; v = vec4(s, t, q.x * 0.5 + "
         "q.y, 1.0); }";
    GLuint g = prog("void main() { gl_FragColor = v; }");
    VS = usual;
    glUniform1f(glGetUniformLocation(g, "k"), 12);
    int n = 0;
    for (int y = 0; y < Y; y++)
        for (int x = 0; x < X - 1; x++)
            for (int c = 0; c < 6; c++, n++) {
                static const int DX[] = {0, 1, 0, 1, 1, 0}, DY[] = {0, 0, 1, 0, 1, 1};
                const int i = x + DX[c], j = y + DY[c];
                p[n][0] = -.95 + 1.9 * i / (X - 1);
                p[n][1] = -.95 + 1.9 * j / Y;
                a[n][0] = i / (X - 1.);
                a[n][1] = j / (double)Y;
                a[n][2] = (i * 7 + j * 3) % 5 / 4.;
                a[n][3] = 1;
            }
    arr(p[0], 2, a[0], 4);
    draw_arrays(GL_TRIANGLES, 0, n);
}
static void s_math(void)
{
    prog("void main() { vec2 q = v.xy * 4.0 - 2.0; float r = length(q); gl_FragColor = vec4(0.5 + 0.5 * sin(r * 6.0), "
         "pow(abs(q.x) * 0.5, 2.2), exp2(-r), atan(q.y, q.x) * 0.15 + 0.5); }");
    quad(-.95, -.95, .95, .95, 0, 1, 1);
}
static void fbo(int w, int h, int depth, GLuint *t)
{
    GLuint f, r;
    *t = tex(w, h, GL_RGBA, GL_UNSIGNED_BYTE, 0, GL_CLAMP_TO_EDGE, 2);
    glGenFramebuffers(1, &f);
    glBindFramebuffer(GL_FRAMEBUFFER, f);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, *t, 0);
    if (depth) {
        glGenRenderbuffers(1, &r);
        glBindRenderbuffer(GL_RENDERBUFFER, r);
        glRenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH_COMPONENT16, w, h);
        glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, r);
    }
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE)
        printf("framebuffer incomplete\n");
    glViewport(0, 0, w, h);
}
static void s_fbo(void)
{
    GLuint t;
    fbo(64, 48, 1, &t);
    glClearColor(.1, .2, .3, 1);
    glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
    glEnable(GL_DEPTH_TEST);
    prog("void main() { gl_FragColor = v; }");
    arr(T3, 2, C3, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glViewport(0, 0, W, H);
    glDisable(GL_DEPTH_TEST);
    prog(TEXFS);
    glBindTexture(GL_TEXTURE_2D, t);
    quad(-.9, -.9, .9, .9, 0, 1, 1);
}
/* parts of a large picture, texel for pixel where z is 1: x, y and z of each in a grid of 4 x 3 */
static void parts(int w, int h, const float (*a)[3])
{
    for (int i = 0; i < 12; i++) {
        float x = -1 + i % 4 * .5, y = -1 + i / 4 * 2 / 3., p[] = {x, y, x + .5, y, x, y + 2 / 3., x + .5, y + 2 / 3.},
              s = a[i][0] / w, t = a[i][1] / h, u = 40 / a[i][2] / w, v = 40 / a[i][2] / h,
              c[] = {s, t, 0, 1, s + u, t, 0, 1, s, t + v, 0, 1, s + u, t + v, 0, 1};
        arr(p, 2, c, 4);
        draw_arrays(GL_TRIANGLE_STRIP, 0, 4);
    }
}
static void s_fbo_big(void)
{
    GLuint t;
    fbo(3000, 4096, 1, &t);
    glClearColor(.1, .2, .3, 1);
    glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
    glEnable(GL_DEPTH_TEST);
    prog("void main() { gl_FragColor = v; }");
    arr(T3, 2, C3, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
    glEnable(GL_SCISSOR_TEST);
    glScissor(1990, 1000, 900, 2100);
    prog("void main() { gl_FragColor = vec4(fract(gl_FragCoord.xy / 64.0), fract(gl_FragCoord.y / 4096.0), 1.0); }");
    quad(-1, -1, 1, 1, .5, 1, 1);
    glScissor(2040, 3060, 20, 30);
    glClearColor(1, 1, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glDisable(GL_SCISSOR_TEST);
    glDisable(GL_DEPTH_TEST);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glViewport(0, 0, W, H);
    prog(TEXFS);
    glBindTexture(GL_TEXTURE_2D, t);
    const float a[12][3] = {{.3, .3, .01},   {2028, 1004, 1}, {2028, 2028, 1}, {2035, 3052, 1},
                            {1970, 980, 1},  {2860, 3080, 1}, {2960, 4056, 1}, {1000, 1004, 1},
                            {1340, 3660, 1}, {2028, 1500, 1}, {300, 400, 1},   {1400, 2040, 1}};
    parts(3000, 4096, a);
}
static void s_tex_big(void)
{
    prog(TEXFS);
    const float a[12][3] = {{0, 0, .5},    {4056, 0, 1},   {4056, 24, 4},   {4083, 50, 3},
                            {2040, 10, 1}, {2040, 10, 4},  {3000.25, 3, 1}, {3333, 12, 5},
                            {4090, 3, 8},  {1023, 5, 2.5}, {3500, 0, .25},  {4095, 63, 16}};
    tex(4096, 64, GL_RGBA, GL_UNSIGNED_BYTE, 1, GL_REPEAT, 1);
    parts(4096, 64, a);
}
static void s_tex_big_nearest(void)
{
    prog(TEXFS);
    const float a[12][3] = {{.3, .3, .5},  {0, 4056, 1},  {24, 4056, 4},      {30, 4083, 3},
                            {10, 2040, 1}, {10, 2040, 4}, {3.25, 3000.25, 1}, {12, 3333, 5},
                            {3, 4090, 8},  {5, 1023, 3},  {0, 3500, .4},      {36, 4095, 16}};
    tex(40, 4096, GL_RGBA, GL_UNSIGNED_BYTE, 4, GL_CLAMP_TO_EDGE, 1);
    parts(40, 4096, a);
}
static void s_fbo_16bit(void)
{
    static const GLenum F[] = {GL_RGB, GL_RGBA, GL_RGBA},
                        T[] = {GL_UNSIGNED_SHORT_5_6_5, GL_UNSIGNED_SHORT_4_4_4_4, GL_UNSIGNED_SHORT_5_5_5_1};
    unsigned d[64];
    for (int i = 0; i < 3; i++) {
        GLuint f, t = tex(32, 32, F[i], T[i], 0, GL_CLAMP_TO_EDGE, i);
        glGenFramebuffers(1, &f);
        glBindFramebuffer(GL_FRAMEBUFFER, f);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, t, 0);
        if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE)
            printf("framebuffer incomplete\n");
        glViewport(0, 0, 32, 32);
        prog("void main() { gl_FragColor = v; }");
        glEnable(GL_BLEND);
        glBlendFunc(GL_DST_ALPHA, GL_ONE_MINUS_DST_ALPHA);
        arr(T3, 2, C3, 4);
        draw_arrays(GL_TRIANGLES, 0, 3);
        glDisable(GL_BLEND);
        glReadPixels(4, 4, 8, 8, GL_RGBA, GL_UNSIGNED_BYTE, d);
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glViewport(0, 0, W, H);
        prog(TEXFS);
        glBindTexture(GL_TEXTURE_2D, t);
        quad(-.95 + i * .65, -.6, -.35 + i * .65, .9, 0, 1, 1);
        tex(8, 8, GL_RGBA, GL_UNSIGNED_BYTE, 0, GL_CLAMP_TO_EDGE, 1);
        glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 8, 8, GL_RGBA, GL_UNSIGNED_BYTE, d);
        quad(-.95 + i * .65, -.95, -.6 + i * .65, -.65, 0, 1, 1);
    }
}
static void s_depth_tex(void)
{
    GLuint t, z;
    fbo(64, 64, 0, &t);
    glGenTextures(1, &z);
    glBindTexture(GL_TEXTURE_2D, z);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_DEPTH_COMPONENT, 64, 64, 0, GL_DEPTH_COMPONENT, GL_UNSIGNED_SHORT, 0);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_TEXTURE_2D, z, 0);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE)
        printf("framebuffer incomplete\n");
    glClear(GL_DEPTH_BUFFER_BIT);
    glEnable(GL_DEPTH_TEST);
    prog("void main() { gl_FragColor = v; }");
    const float q[] = {-.9, -.9, -1, .9, -.7, 1, -.1, .9, .1};
    arr(q, 3, C3, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glViewport(0, 0, W, H);
    glDisable(GL_DEPTH_TEST);
    prog("uniform sampler2D s; void main() { float d = texture2D(s, v.xy).x; gl_FragColor = vec4(d, fract(d * 64.0), "
         "texture2D(s, v.xy).w, 1.0); }");
    glBindTexture(GL_TEXTURE_2D, z);
    quad(-.9, -.9, .9, .9, 0, 1, 1);
}
static void s_fbo_keep(void)
{
    GLuint t, f;
    fbo(64, 64, 1, &t);
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, (GLint *)&f);
    glClear(GL_DEPTH_BUFFER_BIT);
    glEnable(GL_DEPTH_TEST);
    prog("void main() { gl_FragColor = v; }");
    arr(T3, 2, C3, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glViewport(0, 0, W, H);
    quad(-1, -1, -.5, -.5, 0, 1, 1);
    glBindFramebuffer(GL_FRAMEBUFFER, f);
    glViewport(0, 0, 64, 64);
    quad(-.5, -.5, 1, 1, .5, 1, 1);
    quad(-1, 0, 0, 1, -.5, 1, 1);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glViewport(0, 0, W, H);
    glDisable(GL_DEPTH_TEST);
    prog(TEXFS);
    glBindTexture(GL_TEXTURE_2D, t);
    quad(-.4, -.9, .9, .9, 0, 1, 1);
}
static void s_fbo_mip(void)
{
    GLuint t;
    fbo(64, 64, 0, &t);
    prog("void main() { gl_FragColor = v; }");
    arr(T3, 2, C3, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glViewport(0, 0, W, H);
    prog(TEXFS);
    glBindTexture(GL_TEXTURE_2D, t);
    glGenerateMipmap(GL_TEXTURE_2D);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST_MIPMAP_NEAREST);
    quad(-.9, -.9, .9, .9, 0, 4, 4);
    quad(-.2, -.2, .2, .2, 0, 1, 1);
}
static void s_copytex(void)
{
    prog("void main() { gl_FragColor = v; }");
    arr(T3, 2, C3, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
    tex(64, 64, GL_RGBA, GL_UNSIGNED_BYTE, 0, GL_CLAMP_TO_EDGE, 1);
    glCopyTexSubImage2D(GL_TEXTURE_2D, 0, 8, 4, 30, 20, 50, 55);
    prog(TEXFS);
    quad(0, -1, 1, 0, 0, 1, 1);
    glCopyTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 40, 30, 64, 64, 0);
    quad(-1, 0, 0, 1, 0, 1, 1);
}
static void s_read_middle(void)
{
    unsigned d[W * 4];
    prog("void main() { gl_FragColor = v; }");
    glEnable(GL_DEPTH_TEST);
    arr(T3, 2, C3, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
    glReadPixels(0, 50, W, 4, GL_RGBA, GL_UNSIGNED_BYTE, d);
    quad(-1, -1, 0, 0, .5, 1, 1);
    tex(W / 4, 16, GL_RGBA, GL_UNSIGNED_BYTE, 0, GL_CLAMP_TO_EDGE, 1);
    glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, W / 4, 16, GL_RGBA, GL_UNSIGNED_BYTE, d);
    prog(TEXFS);
    quad(0, 0, 1, 1, -.5, 1, 1);
}
static void s_many(void)
{
    GLuint p = prog("uniform vec4 c; uniform sampler2D s; void main() { gl_FragColor = c * texture2D(s, v.xy); }");
    GLint u = glGetUniformLocation(p, "c");
    GLuint t[4];
    for (int i = 0; i < 4; i++)
        t[i] = tex(16 << i % 2, 16, GL_RGBA, GL_UNSIGNED_BYTE, i & 1, GL_REPEAT, i);
    glEnable(GL_BLEND);
    glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
    unsigned r = 5;
    for (int i = 0; i < 400; i++) {
        r = r * 1103515245 + 12345;
        float x = (r >> 8 & 255) / 128. - 1, y = (r >> 16 & 255) / 128. - 1;
        glUniform4f(u, (r & 7) / 7., (r >> 3 & 7) / 7., 1, .7);
        glBindTexture(GL_TEXTURE_2D, t[r >> 24 & 3]);
        quad(x, y, x + .2, y + .25, 0, 1, 1);
    }
}
#define DERIV "#extension GL_OES_standard_derivatives : require\n"
static void s_deriv(void)
{
    prog(DERIV "void main() { gl_FragColor = vec4(0.5 + 20.0 * dFdx(v.x), 0.5 + 20.0 * dFdy(v.y), 0.5 + 10.0 * "
               "dFdx(v.x + v.y) - 5.0 * dFdy(v.x - v.y), 1.0); }");
    const float p[] = {-.9, -.9, .7, -.6, -.5, .9, .9, .5}, a[] = {0, 0, 1, .3, .2, 1.2, 2, 1.5};
    arr(p, 2, a, 2);
    draw_arrays(GL_TRIANGLE_STRIP, 0, 4);
}
static void s_deriv_persp(void)
{
    GLuint p = prog(DERIV "void main() { vec2 q = v.xy * 8.0, w = fwidth(q), e = abs(fract(q) - 0.5); vec2 l = "
                          "smoothstep(vec2(0.0), w * 1.5, e); gl_FragColor = vec4(min(l.x, l.y), w * 0.5, 1.0); }");
    const float m[16] = {1.2, 0, 0, 0, 0, .6, .8, .8, 0, 0, 1, 1, 0, 0, .9, 1.1};
    glUniformMatrix4fv(glGetUniformLocation(p, "m"), 1, 0, m);
    quad(-1, -1, 1, 1, 0, 1, 1);
}
static void s_deriv_branch(void)
{
    prog(DERIV "uniform sampler2D s; void main() { float r = length(v.xy - 0.5), w = fwidth(r); vec4 c = vec4(1.0 - "
               "smoothstep(0.4 - w, 0.4 + w, r)); if (v.x > 0.3) c.r = 30.0 * abs(dFdy(r)); else c.g *= clamp(-30.0 * "
               "dFdx(r), 0.0, 1.0); gl_FragColor = c * (0.5 + 0.5 * texture2D(s, v.xy + dFdx(v.xy) * 4.0)); }");
    tex(32, 32, GL_RGBA, GL_UNSIGNED_BYTE, 1, GL_REPEAT, 1);
    quad(-.9, -.9, .9, .9, 0, 1, 1);
}
static void s_deriv_fbo(void)
{
    GLuint t;
    fbo(64, 48, 0, &t);
    glClearColor(.1, .2, .3, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    prog(DERIV "void main() { gl_FragColor = vec4(0.5 + 8.0 * dFdx(v.x), 0.5 + 8.0 * dFdy(v.y), 0.5 - 8.0 * dFdy(v.x), "
               "1.0); }");
    const float p[] = {-.9, -.9, .7, -.6, -.5, .9, .9, .5}, a[] = {0, 0, 1, .3, .2, 1.2, 2, 1.5};
    arr(p, 2, a, 2);
    draw_arrays(GL_TRIANGLE_STRIP, 0, 4);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glViewport(0, 0, W, H);
    prog(TEXFS);
    glBindTexture(GL_TEXTURE_2D, t);
    quad(-.9, -.9, .9, .9, 0, 1, 1);
}
static void s_varyings(void)
{
    static const char
        *vs = "attribute vec4 p; attribute vec4 a; varying float q; varying vec2 r; varying vec3 s; varying vec4 t, u; "
              "void main() { gl_Position = p; q = a.x; r = a.yz; s = a.wxy * 0.5; t = a.zwxy; u = vec4(1.0) - a; }",
        *fs = "precision mediump float; varying float q; varying vec2 r; varying vec3 s; varying vec4 t, u; void "
              "main() { gl_FragColor = vec4(q * s.x, r.y * t.w, u.z * s.z, 1.0) + t * 0.2 + r.xyxy * 0.1; }";
    GLuint p = glCreateProgram();
    glAttachShader(p, shader(GL_VERTEX_SHADER, vs));
    glAttachShader(p, shader(GL_FRAGMENT_SHADER, fs));
    glBindAttribLocation(p, 0, "p");
    glBindAttribLocation(p, 1, "a");
    glLinkProgram(p);
    glUseProgram(p);
    arr(T3, 2, C3, 4);
    draw_arrays(GL_TRIANGLES, 0, 3);
}

#define S(n) {#n, s_##n}
/* a shadow on a sloped floor, as in Neverball: one texture with nothing near its border, one that picks a half of space, the floor's own. Most triangles do not reach the shadow */
static void floor_at(float u0, float v0, int from)
{
    enum { N = 12 };
    static float p[N * N * 6][3], a[N * N * 6][4];
    int n = 0;
    for (int y = 0; y < N; y++)
        for (int x = 0; x < N; x++)
            for (int k = 0; k < 6; k++) {
                static const int dx[6] = {0, 1, 0, 0, 1, 1}, dy[6] = {0, 0, 1, 1, 0, 1};
                const float u = (x + dx[k]) / (float)N, v = (y + dy[k]) / (float)N;
                p[n][0] = u * 2 - 1;
                p[n][1] = v * 2 - 1;
                p[n][2] = 0;
                a[n][0] = u;
                a[n][1] = v;
                a[n][2] = (u - u0) * 4 + .5f;
                a[n++][3] = (v - v0) * 4 + .5f;
            }
    arr(p[0], 3, a[0], 4);
    for (int k = 0; k < from; k++)
        draw_arrays(GL_TRIANGLES, 0, n);
}
static void s_shadow(void)
{
    static unsigned char sh[128 * 128 * 2];
    for (int y = 0; y < 128; y++)
        for (int x = 0; x < 128; x++) {
            const float d = hypotf(x - 63.5f, y - 63.5f) / 32;
            sh[(y * 128 + x) * 2 + 1] = d < 1 ? 255 * (1 - d * d) : 0;
        }
    static const unsigned char half[4] = {255, 255, 0, 0};
    GLuint n[2];
    GLuint p = prog("uniform sampler2D s, t, u; uniform float h; void main() { float a = texture2D(u, v.zw).a, b = "
                    "texture2D(t, vec2(0.0, v.y + h)).a; vec4 c = vec4(v.x, 1.0, v.y, 0.9); gl_FragColor = "
                    "texture2D(s, v.xy * 3.0) * vec4(c.rgb * (1.0 - a) * b + c.rgb * (1.0 - b), c.a); }");
    const float m[16] = {1.7, 0, 0, 0, 0, .9, .9, .95, 0, 0, 1, 0, 0, -.25, -.1, 1.1};
    glUniformMatrix4fv(glGetUniformLocation(p, "m"), 1, 0, m);
    glUniform1i(glGetUniformLocation(p, "s"), 0);
    glUniform1i(glGetUniformLocation(p, "t"), 1);
    glUniform1i(glGetUniformLocation(p, "u"), 2);
    glActiveTexture(GL_TEXTURE0);
    tex(64, 64, GL_RGBA, GL_UNSIGNED_BYTE, 3, GL_REPEAT, 3);
    glGenTextures(2, n);
    for (int k = 0; k < 2; k++) {
        glActiveTexture(GL_TEXTURE1 + k);
        glBindTexture(GL_TEXTURE_2D, n[k]);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_LUMINANCE_ALPHA, k ? 128 : 1, k ? 128 : 2, 0, GL_LUMINANCE_ALPHA,
                     GL_UNSIGNED_BYTE, k ? sh : half);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        if (k)
            glGenerateMipmap(GL_TEXTURE_2D);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, k ? GL_LINEAR_MIPMAP_LINEAR : GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, k ? GL_LINEAR : GL_NEAREST);
    }
    glEnable(GL_DEPTH_TEST);
    glDepthFunc(GL_LEQUAL);
    glClear(GL_DEPTH_BUFFER_BIT);
    glEnable(GL_BLEND);
    glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
    const GLint h = glGetUniformLocation(p, "h");
    glUniform1f(h, 0);
    floor_at(.3, .35, 10);
    glUniform1f(h, .2);
    floor_at(.6, .8, 1);
    glUniform1f(h, 0);
    floor_at(.97, .1, 1);
}
/* dot products: light on a ball, with a normalised vector, a reflection, and products of 2, 3 and 4 numbers, also with a constant and a swizzle */
static void s_dots(void)
{
    GLuint p =
        prog("uniform vec3 l; uniform vec4 k; void main() { vec2 q = v.xy * 2.2 - 1.1; float r = dot(q, q); if (r > "
             "1.0) { gl_FragColor = vec4(dot(v.xyxy, k), dot(v.yx, k.zw), 0.2, 1.0); return; }"
             " vec3 n = normalize(vec3(q, sqrt(1.0 - r))), h = reflect(-l, n); float d = max(dot(n, l), 0.0), s = "
             "pow(max(h.z, 0.0), 8.0);"
             " gl_FragColor = vec4(d * vec3(0.9, 0.5, 0.2) + s * 0.4 + 0.1 * dot(n.zxy, vec3(0.2, 0.7, 0.1)), 1.0); }");
    glUniform3f(glGetUniformLocation(p, "l"), .48, .6, .64);
    glUniform4f(glGetUniformLocation(p, "k"), .2, .3, .1, .4);
    quad(-.9, -.9, .9, .9, 0, 1, 1);
}
/* ETC1 (OES_compressed_ETC1_RGB8_texture), which Mesa decodes: random blocks, any 8 bytes are valid; all levels, linear filters, a level loaded again (ETC1 has no glCompressedTexSubImage2D) */
static void s_etc1(void)
{
    unsigned char d[32 * 16 / 2 + 8];
    unsigned r = 99;
    for (unsigned i = 0; i < sizeof d; i++) {
        r = r * 1103515245 + 12345;
        d[i] = r >> 16;
    }
    GLuint n;
    glGenTextures(1, &n);
    glBindTexture(GL_TEXTURE_2D, n);
    glCompressedTexImage2D(GL_TEXTURE_2D, 0, 0x8D64, 32, 16, 0, 256, d);
    glCompressedTexImage2D(GL_TEXTURE_2D, 1, 0x8D64, 16, 8, 0, 64, d + 64);
    for (int l = 2; l < 6; l++) {
        const int w = 32 >> l ? 32 >> l : 1, h = 16 >> l ? 16 >> l : 1;
        glCompressedTexImage2D(GL_TEXTURE_2D, l, 0x8D64, w, h, 0, (w + 3) / 4 * ((h + 3) / 4) * 8, d + 8 * l);
    }
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR_MIPMAP_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    prog("uniform sampler2D s; void main() { gl_FragColor = texture2D(s, v.xy); }");
    shift = .003f;
    quad(-1, -1, 0, 0, 0, 1, 1);
    quad(0, -1, .2f, -.9f, 0, 1, 1);
    glCompressedTexImage2D(GL_TEXTURE_2D, 0, 0x8D64, 32, 16, 0, 256, d + 8);
    quad(-1, 0, 1, 1, 0, 1, 1);
    shift = 0;
    GLenum e = glGetError();
    if (e)
        printf("GL error 0x%x\n", e);
}
/* GL_MIN_EXT and GL_MAX_EXT blending (core level 4): over a gradient, four equations for colour, and MIN or MAX for alpha alone */
static void s_minmax(void)
{
    GLuint p = prog("void main() { gl_FragColor = v; }");
    (void)p;
    static const float q[8] = {-1, -1, 1, -1, -1, 1, 1, 1};
    static const float bg[16] = {0, .2f, 1, 0, 1, .5f, 0, 1, 0, .8f, .3f, .5f, 1, .1f, .6f, .2f},
                       fg[16] = {1, 1, 0, 1, 0, .4f, 1, 0, .6f, 0, .7f, .9f, .2f, .9f, .4f, .3f};
    static const GLenum rgb[4] = {GL_MIN_EXT, GL_MAX_EXT, GL_FUNC_ADD, GL_MIN_EXT},
                        alpha[4] = {GL_MAX_EXT, GL_MIN_EXT, GL_MIN_EXT, GL_FUNC_REVERSE_SUBTRACT};
    glEnable(GL_BLEND);
    for (int k = 0; k < 4; k++) {
        glViewport(k * W / 4, 0, W / 4, H);
        glDisable(GL_BLEND);
        arr(q, 2, bg, 4);
        draw_arrays(GL_TRIANGLE_STRIP, 0, 4);
        glEnable(GL_BLEND);
        glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
        glBlendEquationSeparate(rgb[k], alpha[k]);
        arr(q, 2, fg, 4);
        draw_arrays(GL_TRIANGLE_STRIP, 0, 4);
    }
    glBlendEquation(GL_FUNC_ADD);
    glDisable(GL_BLEND);
    glViewport(0, 0, W, H);
}
/* bool uniforms that only choose: the driver makes a program for their values, at most four, then one for any. All eight values of three, twice */
static void s_bools(void)
{
    GLuint p = prog("uniform bool a, b, c; void main() { vec4 o = v; if (a) o.r = 1. - o.r; if (b) o.g *= .5; if (c) "
                    "o.b = o.b * o.b; gl_FragColor = o; }");
    const GLint u[3] = {glGetUniformLocation(p, "a"), glGetUniformLocation(p, "b"), glGetUniformLocation(p, "c")};
    static const float q[8] = {-1, -1, 1, -1, -1, 1, 1, 1}, cl[16] = {0, 0, 1, 1, 1, 0, 0, 1, 0, 1, 0, 1, 1, 1, .5f, 1};
    for (int k = 0; k < 16; k++) {
        for (int i = 0; i < 3; i++)
            glUniform1i(u[i], k >> i & 1);
        glViewport(k % 8 * W / 8, k / 8 * H / 2, W / 8, H / 2);
        arr(q, 2, cl, 4);
        draw_arrays(GL_TRIANGLE_STRIP, 0, 4);
    }
    glViewport(0, 0, W, H);
}
/* ASTC (KHR_texture_compression_astc_ldr), which Mesa decodes: random blocks, 4 x 4 and 8 x 8, plain and sRGB; blocks that are not valid come out in the error colour */
static void s_astc(void)
{
    static const GLenum F[4] = {0x93B0, 0x93B7, 0x93D0, 0x93D7};
    static const int B[4] = {4, 8, 4, 8};
    static unsigned char d[32 * 32];
    unsigned r = 3;
    for (unsigned i = 0; i < sizeof d; i++) {
        r = r * 1103515245 + 12345;
        d[i] = r >> 16;
    }
    prog("uniform sampler2D s; void main() { gl_FragColor = texture2D(s, v.xy); }");
    for (int k = 0; k < 4; k++) {
        GLuint n;
        glGenTextures(1, &n);
        glBindTexture(GL_TEXTURE_2D, n);
        glCompressedTexImage2D(GL_TEXTURE_2D, 0, F[k], 32, 24, 0, 32 / B[k] * ((24 + B[k] - 1) / B[k]) * 16, d + 7 * k);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, k & 2 ? GL_LINEAR : GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        shift = .003f;
        quad(-1 + (k & 1), k & 2 ? 0 : -1, (k & 1), k & 2 ? 1 : 0, 0, 1, 1);
        shift = 0;
    }
    GLenum e = glGetError();
    if (e)
        printf("GL error 0x%x\n", e);
}
/* S3TC (EXT_texture_compression_s3tc): DXT1 without and with alpha, DXT3, DXT5; random blocks, 24 x 12 with all levels, blended over a gradient, and a glCompressedTexSubImage2D. Clamped: linear filters do not cross the seam of a repeat that is not a power of two (SPEC) */
static void s_s3tc(void)
{
    static const GLenum F[4] = {0x83F0, 0x83F1, 0x83F2, 0x83F3};
    static unsigned char d[24 * 12 * 2];
    unsigned r = 7;
    for (unsigned i = 0; i < sizeof d; i++) {
        r = r * 1103515245 + 12345;
        d[i] = r >> 16;
    }
    static const float q[8] = {-1, -1, 1, -1, -1, 1, 1, 1}, c[16] = {1, 0, 0, 1, 0, 1, 0, 1, 0, 0, 1, 1, 1, 1, 1, 1};
    prog("void main() { gl_FragColor = v; }");
    arr(q, 2, c, 4);
    draw_arrays(GL_TRIANGLE_STRIP, 0, 4);
    prog("uniform sampler2D s; void main() { gl_FragColor = texture2D(s, v.xy); }");
    glEnable(GL_BLEND);
    glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
    for (int k = 0; k < 4; k++) {
        const int b = k < 2 ? 8 : 16;
        GLuint n;
        glGenTextures(1, &n);
        glBindTexture(GL_TEXTURE_2D, n);
        for (int l = 0, w = 24, h = 12;; l++, w = w > 1 ? w / 2 : 1, h = h > 1 ? h / 2 : 1) {
            glCompressedTexImage2D(GL_TEXTURE_2D, l, F[k], w, h, 0, (w + 3) / 4 * ((h + 3) / 4) * b,
                                   d + 16 * l + 5 * k);
            if (w == 1 && h == 1)
                break;
        }
        if (k == 3)
            glCompressedTexSubImage2D(GL_TEXTURE_2D, 0, 8, 4, 8, 4, F[k], 2 * b, d + 300);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR_MIPMAP_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, k & 1 ? GL_LINEAR : GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        shift = .003f;
        quad(-1 + k * .5f, -.2f, -.52f + k * .5f, 1, 0, 1, 1);
        quad(-1 + k * .5f, -1, -.9f + k * .5f, -.9f, 0, 1, 1);
        shift = 0;
    }
    glDisable(GL_BLEND);
    GLenum e = glGetError();
    if (e)
        printf("GL error 0x%x\n", e);
}
/* a render target with mipmaps, read and drawn in turns: after no clear, a clear of a part, of everything; the levels made anew each time, at last only some of them */
static void s_target_levels(void)
{
    static const int N[][2] = {{64, 64}, {90, 58}};
    GLuint own = prog("void main() { gl_FragColor = v; }"),
           map = prog("uniform sampler2D s; void main() { gl_FragColor = texture2D(s, v.xy); }");
    for (int k = 0; k < 8; k++) {
        static GLuint t[2], f[2];
        const int n = k / 4, w = N[n][0], h = N[n][1], z = k % 4;
        if (!z) {
            fbo(w, h, 0, &t[n]);
            GLint g;
            glGetIntegerv(GL_FRAMEBUFFER_BINDING, &g);
            f[n] = g;
            glBindTexture(GL_TEXTURE_2D, t[n]);
            glGenerateMipmap(GL_TEXTURE_2D);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST_MIPMAP_NEAREST);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        }
        glBindTexture(GL_TEXTURE_2D, t[n]);
        glBindFramebuffer(GL_FRAMEBUFFER, f[n]);
        glViewport(0, 0, w, h);
        glUseProgram(own);
        glClearColor(.2f * z, .5f, 1 - .2f * z, 1);
        if (z == 2) {
            glEnable(GL_SCISSOR_TEST);
            glScissor(5, 7, 30, 21);
        }
        if (z) {
            if (z > 1)
                glClear(GL_COLOR_BUFFER_BIT);
        } else
            glClear(GL_COLOR_BUFFER_BIT);
        glDisable(GL_SCISSOR_TEST);
        const float s = .3f + .2f * z, p[6] = {-s, -s, s, -s, z * .2f, s};
        arr(p, 2, C3, 4);
        draw_arrays(GL_TRIANGLES, 0, 3);
        if (z < 3 || n)
            glGenerateMipmap(GL_TEXTURE_2D);
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glUseProgram(map);
        for (int l = 0; l < 3; l++) {
            static const float q[8] = {-1, -1, 1, -1, -1, 1, 1, 1},
                               c[16] = {0, 0, 0, 1, 1, 0, 0, 1, 0, 1, 0, 1, 1, 1, 0, 1};
            glViewport(k % 4 * W / 4, n * H / 2 + (l ? h + 2 + (l > 1 ? h / 2 + 2 : 0) : 0), w >> l, h >> l);
            arr(q, 2, c, 4);
            draw_arrays(GL_TRIANGLE_STRIP, 0, 4);
        }
    }
}
/* more vertices in one draw than 16 bits can count: 24,000 triangles, as they are and through 32-bit numbers that go backwards */
static void s_large(void)
{
    enum { X = 120, Y = 100, N = X * Y * 6 };
    static float p[N][2], a[N][4];
    static GLuint e[N];
    prog("void main() { gl_FragColor = v; }");
    for (int i = 0; i < N; i++) {
        const int q = i / 6, k = "\0\1\2\2\1\3"[i % 6];
        p[i][0] = (q % X + (k & 1)) / (X * .5f) * .95f - .95f;
        p[i][1] = (q / X + (k >> 1)) / (float)Y * .9f - .95f;
        a[i][0] = q % X / (float)X;
        a[i][1] = q / X / (float)Y;
        a[i][2] = i / (float)N;
        a[i][3] = 1;
        e[N - 1 - i] = i;
    }
    arr(p[0], 2, a[0], 4);
    draw_arrays(GL_TRIANGLES, 0, N);
    for (int i = 0; i < N; i++)
        p[i][1] += .95f;
    glDrawElements(GL_TRIANGLES, N, GL_UNSIGNED_INT, e);
}
static const struct {
    const char *n;
    void (*f)(void);
} A[] = {S(minmax),
         S(bools),
         S(astc),
         S(s3tc),
         S(etc1),
         S(target_levels),
         S(large),
         S(dots),
         S(shadow),
         S(clear),
         S(flat),
         S(smooth),
         S(persp),
         S(clip),
         S(strip_fan),
         S(indexed),
         S(lines_points),
         S(lines_thin),
         S(pointcoord),
         S(tex_nearest),
         S(tex_linear),
         S(tex_mip),
         S(tex_formats),
         S(tex_npot),
         S(tex_npot_repeat),
         S(subimage),
         S(cube),
         S(bias),
         S(two_tex),
         S(blend),
         S(scissor_clipped),
         S(viewport_sides),
         S(es1_clip_plane),
         S(mask),
         S(depth),
         S(depth_range),
         S(offset),
         S(stencil),
         S(stencil_two),
         S(cull),
         S(fragcoord),
         S(discard),
         S(branch_loop),
         S(loop_rounds),
         S(vertex_flow),
         S(math),
         S(fbo),
         S(fbo_big),
         S(tex_big),
         S(tex_big_nearest),
         S(fbo_16bit),
         S(depth_tex),
         S(fbo_keep),
         S(fbo_mip),
         S(copytex),
         S(read_middle),
         S(many),
         S(deriv),
         S(deriv_persp),
         S(deriv_branch),
         S(deriv_fbo),
         S(varyings)};

int main(int c, char **v)
{
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLint n;
    EGLConfig g;
    static unsigned char px[W * H * 4];
    if (!eglInitialize(d, 0, 0)) {
        printf("no EGL\n");
        return 1;
    }
    if (getenv("SHIFT"))
        shift = atof(getenv("SHIFT"));
    const EGLint ca[] = {EGL_SURFACE_TYPE,
                         EGL_PBUFFER_BIT,
                         EGL_RENDERABLE_TYPE,
                         EGL_OPENGL_ES_BIT | EGL_OPENGL_ES2_BIT,
                         EGL_RED_SIZE,
                         8,
                         EGL_GREEN_SIZE,
                         8,
                         EGL_BLUE_SIZE,
                         8,
                         EGL_ALPHA_SIZE,
                         8,
                         EGL_DEPTH_SIZE,
                         24,
                         EGL_STENCIL_SIZE,
                         8,
                         EGL_NONE},
                 sa[] = {EGL_WIDTH, W, EGL_HEIGHT, H, EGL_NONE}, xa[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE},
                 x1[] = {EGL_CONTEXT_CLIENT_VERSION, 1, EGL_NONE};
    if (!eglChooseConfig(d, ca, &g, 1, &n) || !n) {
        printf("no config\n");
        return 1;
    }
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLSurface s = eglCreatePbufferSurface(d, g, sa);
    for (unsigned i = 0; i < sizeof A / sizeof *A; i++) {
        if (c > 2 && strcmp(v[2], A[i].n))
            continue;
        /* (a scene es1_*: an OpenGL ES 1.1 context) */
        EGLContext x = eglCreateContext(d, g, EGL_NO_CONTEXT, strncmp(A[i].n, "es1_", 4) ? xa : x1);
        if (!x || !eglMakeCurrent(d, s, s, x)) {
            printf("no context\n");
            return 1;
        }
        if (!i)
            fprintf(stderr, "%s, %s\n", glGetString(GL_RENDERER), glGetString(GL_VERSION));
        glViewport(0, 0, W, H);
        glClearColor(0, 0, 0, 1);
        glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT);
        given[0].p = NULL;
        A[i].f();
        glReadPixels(0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, px);
        GLenum e = glGetError();
        if (e)
            printf("%s: GL error %x\n", A[i].n, e);
        char f[512];
        snprintf(f, sizeof f, "%s/%s.rgba", v[1], A[i].n);
        FILE *o = fopen(f, "wb");
        fwrite(px, 1, sizeof px, o);
        fclose(o);
        eglMakeCurrent(d, 0, 0, 0);
        eglDestroyContext(d, x);
    }
    return 0;
}
