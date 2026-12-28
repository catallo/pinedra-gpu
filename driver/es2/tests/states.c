// SPDX-License-Identifier: GPL-3.0-only
/* states.c - Draws that follow each other with other programs, arrays and textures: what Mesa leaves out since the state
 * did not change (hook.py) must be what really did not. Each draw fills a cell of the picture or puts a point in it, and
 * differs from the one before in just one thing; "case NAME ok" when the pixels are those of that draw alone. */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
enum { C = 16, W = 8 * C };
static struct { char name[40]; int x, y; unsigned rgb; } want[128];
static int cells, wants;
static GLuint sh(GLenum t, const char *s)
{
    GLuint h = glCreateShader(t);
    glShaderSource(h, 1, &s, 0);
    glCompileShader(h);
    return h;
}
static GLuint prog(const char *vs, const char *fs)
{
    char f[600];
    GLuint p = glCreateProgram();
    snprintf(f, sizeof f, "precision highp float; varying vec4 v; uniform sampler2D s, t; void main() { gl_FragColor = %s; }", fs);
    glAttachShader(p, sh(GL_VERTEX_SHADER, vs));
    glAttachShader(p, sh(GL_FRAGMENT_SHADER, f));
    glBindAttribLocation(p, 0, "a");
    glBindAttribLocation(p, 1, "b");
    glBindAttribLocation(p, 2, "c");
    glLinkProgram(p);
    glUseProgram(p);
    glUniform1i(glGetUniformLocation(p, "t"), 1);
    return p;
}
static void cell(void)
{
    glViewport(cells % 8 * C, cells / 8 * C, C, C), cells++;
}
/* the pixel x, y of the last cell */
static void expect(const char *name, int x, int y, unsigned rgb)
{
    snprintf(want[wants].name, sizeof want->name, "%s", name);
    want[wants].x = (cells - 1) % 8 * C + x, want[wants].y = (cells - 1) / 8 * C + y, want[wants++].rgb = rgb;
}
static void quad(const char *name, GLuint p, unsigned rgb)
{
    cell();
    glUseProgram(p);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    expect(name, 5, 5, rgb);
}
/* a point at pixel 8, 8: is 5, 5 in it? */
static void point(const char *name, GLuint p, unsigned middle, unsigned corner)
{
    cell();
    glUseProgram(p);
    glDrawArrays(GL_POINTS, 4, 1);
    expect(name, 8, 8, middle), expect(name, 5, 5, corner);
}
static GLuint texture(unsigned left, unsigned right, GLenum filter)
{
    GLuint t;
    const unsigned px[] = {left | 0xff000000, right | 0xff000000};
    glGenTextures(1, &t);
    glBindTexture(GL_TEXTURE_2D, t);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, filter);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, filter);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 2, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE, px);
    return t;
}
#define R 0x0000ffu
#define G 0x00ff00u
#define B 0xff0000u
#define K 0x000000u
int main(void)
{
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    const EGLint ca[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8,
                         EGL_NONE},
                 sa[] = {EGL_WIDTH, W, EGL_HEIGHT, W, EGL_NONE}, xa[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    EGLint n;
    EGLConfig g;
    if (!eglInitialize(d, 0, 0) || !eglChooseConfig(d, ca, &g, 1, &n) || !n)
        return 1;
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLSurface s = eglCreatePbufferSurface(d, g, sa);
    eglMakeCurrent(d, s, s, eglCreateContext(d, g, EGL_NO_CONTEXT, xa));
#define IN "attribute vec4 a; varying vec4 v; "
    const GLuint red = prog(IN "void main() { v = vec4(1, 0, 0, 1); gl_Position = a; }", "v"),
                 blue = prog(IN "void main() { v = vec4(0, 0, 1, 1); gl_Position = a; }", "v"),
                 with_b = prog(IN "attribute vec4 b; void main() { v = b; gl_Position = a; }", "v"),
                 with_c = prog(IN "attribute vec4 c; void main() { v = c; gl_Position = a; }", "v"),
                 big = prog(IN "void main() { v = vec4(1, 0, 0, 1); gl_PointSize = 9.0; gl_Position = a; }", "v"),
                 small = prog(IN "void main() { v = vec4(0, 0, 1, 1); gl_PointSize = 1.0; gl_Position = a; }", "v"),
                 none = prog(IN "void main() { v = vec4(0, 1, 0, 1); gl_Position = a; }", "v"),
                 at = prog(IN "void main() { v = vec4(0, 0, 1, 1); gl_PointSize = 9.0; gl_Position = a; }",
                           "vec4(step(0.4, gl_PointCoord.x), step(gl_PointCoord.x, 0.4), 0, 1)"),
                 tex = prog(IN "void main() { v = a * 0.5 + 0.5; gl_Position = a; }", "texture2D(s, v.xy)"),
                 other = prog(IN "void main() { v = a * 0.5 + 0.5; gl_Position = a; }", "texture2D(s, v.xy).bgra"),
                 two = prog(IN "void main() { v = a * 0.5 + 0.5; gl_Position = a; }",
                            "texture2D(s, v.xy) * vec4(1, 0, 1, 1) + texture2D(t, v.xy) * vec4(0, 1, 0, 1)");
    static const float pos[] = {-1, -1, 1, -1, -1, 1, 1, 1, 0.0625f, 0.0625f},
                       col[] = {0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0};
    GLuint vb[2];
    glGenBuffers(2, vb);
    glBindBuffer(GL_ARRAY_BUFFER, vb[0]);
    glBufferData(GL_ARRAY_BUFFER, sizeof pos, pos, GL_STATIC_DRAW);
    glVertexAttribPointer(0, 2, GL_FLOAT, 0, 0, 0);
    glEnableVertexAttribArray(0);
    glBindBuffer(GL_ARRAY_BUFFER, vb[1]);
    glBufferData(GL_ARRAY_BUFFER, sizeof col, col, GL_STATIC_DRAW);
    glVertexAttribPointer(1, 3, GL_FLOAT, 0, 0, 0);
    glEnableVertexAttribArray(1);
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    /* the vertex shader's inputs: the same, one more, another, a constant one that changes while no program reads it */
    glVertexAttrib4f(2, 1, 0, 0, 1);
    quad("first", red, R);
    quad("same_inputs", blue, B);
    quad("one_input_more", with_b, G);
    quad("another_input", with_c, R);
    quad("one_less", blue, B);
    glVertexAttrib4f(2, 0, 1, 0, 1);
    quad("constant_not_read", red, R);
    quad("constant_changed_before", with_c, G);
    glVertexAttrib4f(2, 0, 0, 1, 1);
    quad("constant_changed", with_c, B);
    glDisableVertexAttribArray(1);
    glVertexAttrib4f(1, 1, 0, 0, 1);
    quad("array_not_read_disabled", red, R);
    quad("disabled_read", with_b, R);
    glEnableVertexAttribArray(1);
    quad("enabled_read", with_b, G);
    /* points: their size by the program, none, and their coordinates */
    point("point_big", big, R, R);
    point("point_small", small, B, K);
    point("point_big_again", big, R, R);
    point("point_no_size", none, G, K);
    point("point_after_no_size", big, R, R);
    point("point_coordinates", at, R, G);
    point("point_no_coordinates", big, R, R);
    point("point_coordinates_after_no_size", none, G, K);
    point("point_coordinates_again", at, R, G);
    quad("triangles_after_points", red, R);
    /* textures: another picture with the same filter, another filter, more units, a filter changed while not bound */
    const GLuint rb = texture(R, B, GL_NEAREST), gb = texture(G, B, GL_NEAREST), mix = texture(R, G, GL_LINEAR);
    const unsigned M = 0x006f90; /* linear, between red and green at pixel 7 */
    glBindTexture(GL_TEXTURE_2D, rb);
    quad("texture", tex, R), expect("texture", 7, 5, R);
    glBindTexture(GL_TEXTURE_2D, gb);
    quad("texture_same_filter", tex, G), expect("texture_same_filter", 7, 5, G);
    glBindTexture(GL_TEXTURE_2D, mix);
    quad("texture_other_filter", tex, 0x00308fu | 1u << 31), expect("texture_other_filter", 7, 5, M | 1u << 31);
    glBindTexture(GL_TEXTURE_2D, rb);
    quad("texture_filter_back", tex, R), expect("texture_filter_back", 7, 5, R);
    quad("texture_other_program", other, B), expect("texture_other_program", 7, 5, B);
    glActiveTexture(GL_TEXTURE1), glBindTexture(GL_TEXTURE_2D, gb);
    quad("two_textures", two, R | G);
    glBindTexture(GL_TEXTURE_2D, mix);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    quad("two_textures_filter_changed", two, R), expect("two_textures_filter_changed", 7, 5, R);
    glActiveTexture(GL_TEXTURE0), glBindTexture(GL_TEXTURE_2D, mix);
    quad("one_texture_after_two", tex, R), expect("one_texture_after_two", 7, 5, R);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    quad("texture_filter_changed", tex, 0x00308fu | 1u << 31), expect("texture_filter_changed", 7, 5, M | 1u << 31);
    glActiveTexture(GL_TEXTURE1), glBindTexture(GL_TEXTURE_2D, rb), glActiveTexture(GL_TEXTURE0);
    quad("unit_not_read", tex, 0x00308fu | 1u << 31), expect("unit_not_read", 7, 5, M | 1u << 31);
    /* a program linked again, with other inputs and outputs */
    glUseProgram(red);
    GLuint vs[2];
    glGetAttachedShaders(red, 2, 0, vs);
    const char *src = IN "attribute vec4 b; void main() { v = b; gl_PointSize = 9.0; gl_Position = a; }";
    glShaderSource(vs[0], 1, &src, 0);
    glCompileShader(vs[0]);
    glLinkProgram(red);
    quad("linked_again", red, G);
    point("linked_again_point", red, G, G);

    static unsigned char px[W * W * 4];
    glReadPixels(0, 0, W, W, GL_RGBA, GL_UNSIGNED_BYTE, px);
    if (glGetError())
        puts("GL error");
    for (int i = 0; i < wants; i++) {
        const unsigned char *p = px + (want[i].y * W + want[i].x) * 4;
        int bad = 0;
        /* bit 31: a filtered value, some way off either colour */
        for (int k = 0; k < 3; k++) {
            const int w = want[i].rgb >> 8 * k & 255;
            bad |= want[i].rgb >> 31 ? k < 2 && want[i].x % C == 7 && (p[k] < 64 || p[k] > 192) : abs(p[k] - w) > 1;
        }
        printf("case %s %s", want[i].name, bad ? "wrong" : "ok\n");
        if (bad)
            printf(": %02x%02x%02x, expected %06x (b, g, r)\n", p[2], p[1], p[0], want[i].rgb & 0xffffff);
    }
    return 0;
}
