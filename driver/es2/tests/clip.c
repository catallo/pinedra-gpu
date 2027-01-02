// SPDX-License-Identifier: GPL-3.0-only
/* clip.c - Triangles across the clip planes: clip [PICTURES]. Each picture has random triangles whose corners lie
 * inside, beyond the near and the far plane, behind the eye and far beyond the sides, with one to five varyings, as
 * lists, strips and fans of few or many, with blending or a depth test. Prints a checksum for each picture; run.sh
 * wants the same ones from the driver's own clipper (mf_direct_clip()) and from Mesa's (PND_ES2_CLIP=0). GL's own
 * clip planes, which OpenGL ES 2 does not have, are in scenes.c (es1_clip_plane). */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <stdio.h>
#include <stdlib.h>
enum { W = 320, H = 240, MOST = 1500, WORDS = 4 + 5 * 4 };
static unsigned seed;
static unsigned rnd(unsigned n)
{
    seed = seed * 1103515245 + 12345;
    return (seed >> 12) % n;
}
static float real(float a, float b) { return a + (b - a) * rnd(1 << 16) / 65536; }
static GLuint program(int varyings)
{
    static const char *const size[5] = {"vec4", "vec2", "vec3", "float", "vec4"},
                            *const pick[5] = {"", ".xy", ".xyz", ".x", ""},
                            *const colour[5] = {"v0", "vec4(v1, v1.yx)", "vec4(v2, 1.0)", "vec4(v3)", "v4"};
    char v[1500], f[1500];
    int a = sprintf(v, "attribute vec4 p;\n"), b = sprintf(f, "precision highp float;\n");
    for (int k = 0; k < varyings; k++) {
        a += sprintf(v + a, "attribute vec4 a%d; varying %s v%d;\n", k, size[k], k);
        b += sprintf(f + b, "varying %s v%d;\n", size[k], k);
    }
    a += sprintf(v + a, "void main() { gl_Position = p;\n");
    b += sprintf(f + b, "void main() { gl_FragColor = vec4(0.0)");
    for (int k = 0; k < varyings; k++) {
        a += sprintf(v + a, "v%d = a%d%s;\n", k, k, pick[k]);
        b += sprintf(f + b, " + %s", colour[k]);
    }
    sprintf(v + a, "}");
    sprintf(f + b, "; }");
    GLuint p = glCreateProgram();
    const char *s[2] = {v, f};
    for (int k = 0; k < 2; k++) {
        GLuint h = glCreateShader(k ? GL_FRAGMENT_SHADER : GL_VERTEX_SHADER);
        glShaderSource(h, 1, &s[k], 0);
        glCompileShader(h);
        glAttachShader(p, h);
    }
    glBindAttribLocation(p, 0, "p");
    for (int k = 0; k < varyings; k++) {
        char n[3] = {'a', '0' + k};
        glBindAttribLocation(p, 1 + k, n);
    }
    glLinkProgram(p);
    GLint ok;
    glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok)
        exit(1);
    return p;
}
static void corner(float *o)
{
    const float w = o[3] = rnd(4) ? real(0.2f, 4) : real(-2, 0.3f);
    /* mostly in the picture or near it; some far beyond the guard band, some beyond near or far */
    for (int x = 0; x < 3; x++)
        o[x] = rnd(12) ? real(-1.3f, 1.3f) * w : real(-300, 300);
    for (int k = 4; k < WORDS; k++)
        o[k] = real(-0.2f, 0.6f);
}
int main(int argc, char **argv)
{
    static float v[MOST][WORDS];
    static unsigned char px[W * H * 4];
    const int pictures = argc > 1 ? atoi(argv[1]) : 200;
    const EGLint ca[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_DEPTH_SIZE, 16,
                         EGL_RED_SIZE, 8, EGL_NONE},
                 sa[] = {EGL_WIDTH, W, EGL_HEIGHT, H, EGL_NONE}, xa[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLint n;
    EGLConfig g;
    if (!eglInitialize(d, 0, 0) || !eglChooseConfig(d, ca, &g, 1, &n) || !n)
        return 1;
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLSurface s = eglCreatePbufferSurface(d, g, sa);
    if (!eglMakeCurrent(d, s, s, eglCreateContext(d, g, EGL_NO_CONTEXT, xa)))
        return 1;
    GLuint p[5];
    for (int k = 0; k < 5; k++)
        p[k] = program(k + 1);
    for (int i = 0; i < pictures; i++) {
        seed = i;
        glClearColor(0.1f, 0.1f, 0.2f, 1);
        glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
        for (int e = 1 + rnd(4); e; e--) {
            static const GLenum mode[3] = {GL_TRIANGLES, GL_TRIANGLE_STRIP, GL_TRIANGLE_FAN};
            const int k = rnd(5), count = rnd(8) ? 3 + rnd(12) : 3 + rnd(MOST - 2);
            for (int q = 0; q < count; q++)
                corner(v[q]);
            glUseProgram(p[k]);
            for (int q = 0; q < 6; q++) {
                glVertexAttribPointer(q, 4, GL_FLOAT, 0, sizeof *v, v[0] + 4 * q);
                (q < k + 2 ? glEnableVertexAttribArray : glDisableVertexAttribArray)(q);
            }
            (rnd(2) ? glEnable : glDisable)(GL_BLEND);
            glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
            (rnd(2) ? glEnable : glDisable)(GL_DEPTH_TEST);
            (rnd(3) ? glDisable : glEnable)(GL_CULL_FACE);
            glDrawArrays(mode[rnd(3)], 0, count);
        }
        glReadPixels(0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, px);
        unsigned h = 0;
        for (unsigned q = 0; q < sizeof px; q++)
            h = h * 31 + px[q];
        printf("picture %d %08x\n", i, h);
    }
    return 0;
}
