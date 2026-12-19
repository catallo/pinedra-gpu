// SPDX-License-Identifier: GPL-3.0-only
/* overlay.c - Pinedra's performance overlay in the ES2 driver (mf_overlay.c), drawn at eglSwapBuffers over the
 * program's picture (PND_HUD=1 or 5). The program sets its state once (its program, a texture, a vertex buffer, depth
 * test, blending, a viewport and a scissor that leave out the window's bottom rows, away from the overlay) and then draws each frame with it.
 * The overlay's own state must be gone after the swap: the next frame, read before its swap, is the same with the
 * overlay and without. After the swap the picture has the overlay's panel at the window's top right, and nothing
 * changed elsewhere.
 *
 *     overlay DIR [FRAMES]    writes DIR/before.rgba (the last frame before its swap) and DIR/after.rgba (after)
 *     overlay - FRAMES        only draws and swaps, for PND_ES2_TRACE's count of frames */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
enum { W = 640, H = 480, T = 16 };
static GLuint sh(GLenum t, const char *s)
{
    GLuint h = glCreateShader(t);
    glShaderSource(h, 1, &s, 0);
    glCompileShader(h);
    return h;
}
static void save(const char *dir, const char *name)
{
    static unsigned char px[W * H * 4];
    char path[512];
    glReadPixels(0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, px);
    snprintf(path, sizeof path, "%s/%s", dir, name);
    FILE *f = fopen(path, "wb");
    if (!f || fwrite(px, 1, sizeof px, f) != sizeof px)
        exit(2);
    fclose(f);
}
int main(int argc, char **argv)
{
    const char *dir = argc > 1 ? argv[1] : "-";
    const int frames = argc > 2 ? atoi(argv[2]) : 4;
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    const EGLint ca[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8,
                         EGL_DEPTH_SIZE, 16, EGL_NONE},
                 sa[] = {EGL_WIDTH, W, EGL_HEIGHT, H, EGL_NONE}, xa[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    EGLint n;
    EGLConfig g;
    if (!eglInitialize(d, 0, 0) || !eglChooseConfig(d, ca, &g, 1, &n) || !n)
        return 1;
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLSurface s = eglCreatePbufferSurface(d, g, sa);
    eglMakeCurrent(d, s, s, eglCreateContext(d, g, EGL_NO_CONTEXT, xa));

    GLuint p = glCreateProgram();
    glAttachShader(p, sh(GL_VERTEX_SHADER, "attribute vec4 a; attribute vec4 c; varying vec4 vc; varying vec2 v; "
                                           "void main() { gl_Position = a; vc = c; v = a.xy * 2.0; }"));
    glAttachShader(p, sh(GL_FRAGMENT_SHADER, "precision mediump float; varying vec4 vc; varying vec2 v; "
                                             "uniform sampler2D s; void main() { gl_FragColor = vc * "
                                             "texture2D(s, v); }"));
    glBindAttribLocation(p, 0, "a");
    glBindAttribLocation(p, 1, "c");
    glLinkProgram(p);
    glUseProgram(p);
    static unsigned char tex[T * T * 4];
    for (int y = 0; y < T; y++)
        for (int x = 0; x < T; x++) {
            unsigned char *t = tex + 4 * (y * T + x);
            t[0] = (x ^ y) & 1 ? 255 : 64, t[1] = 16 * x, t[2] = 16 * y, t[3] = 200;
        }
    GLuint t;
    glGenTextures(1, &t);
    glBindTexture(GL_TEXTURE_2D, t);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, T, T, 0, GL_RGBA, GL_UNSIGNED_BYTE, tex);
    /* two quads that cross in depth, each a strip of four of x, y, z, w and r, g, b, a */
    const float v[] = {-1, -1, 0.5f, 1, 1, 0.3f, 0.3f, 1, 1, -1, -0.5f, 1, 1, 0.3f, 0.3f, 1,
                       -1, 1, 0.5f, 1, 1, 0.3f, 0.3f, 1, 1, 1, -0.5f, 1, 1, 0.3f, 0.3f, 1,
                       -0.6f, -0.6f, -0.2f, 1, 0.3f, 1, 0.3f, 0.6f, 0.9f, -0.6f, 0.2f, 1, 0.3f, 1, 0.3f, 0.6f,
                       -0.6f, 0.9f, -0.2f, 1, 0.3f, 1, 0.3f, 0.6f, 0.9f, 0.9f, 0.2f, 1, 0.3f, 1, 0.3f, 0.6f};
    GLuint b;
    glGenBuffers(1, &b);
    glBindBuffer(GL_ARRAY_BUFFER, b);
    glBufferData(GL_ARRAY_BUFFER, sizeof v, v, GL_STATIC_DRAW);
    glVertexAttribPointer(0, 4, GL_FLOAT, 0, 32, (void *)0);
    glVertexAttribPointer(1, 4, GL_FLOAT, 0, 32, (void *)16);
    glEnableVertexAttribArray(0);
    glEnableVertexAttribArray(1);
    glEnable(GL_DEPTH_TEST);
    glEnable(GL_BLEND);
    glBlendFunc(GL_ONE, GL_ONE);
    glViewport(0, 20, W, H - 20);
    glEnable(GL_SCISSOR_TEST);
    glScissor(0, 40, W, H - 40);
    glClearColor(0.1f, 0.15f, 0.2f, 1);

    for (int f = 1; f <= frames; f++) {
        glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        glDrawArrays(GL_TRIANGLE_STRIP, 4, 4);
        if (f == frames && strcmp(dir, "-"))
            save(dir, "before.rgba");
        eglSwapBuffers(d, s);
    }
    if (strcmp(dir, "-"))
        save(dir, "after.rgba");
    return 0;
}
