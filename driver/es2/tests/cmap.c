// SPDX-License-Identifier: GPL-3.0-only
/* cmap.c - Clear maps (SPEC_ES2 §7, mf_cmap_take): a tile that holds the clear's colour in memory already is not
 * written again. Each case draws frames of a clear and a small square and reads each frame back: every pixel must be
 * the square's colour inside it and the clear's outside, whatever the frames before left and whatever the CPU wrote
 * into the target between them. It prints "case NAME ok", or "case NAME bad" with the first wrong pixel; run.sh wants
 * ok for all, and tiles kept (PND_ES2_STATS=1) in the window's frames. */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
enum { W = 256, H = 192, S = 128 };
static GLuint prog;
static GLint at_color;
static unsigned char px[W * H * 4];
static GLuint sh(GLenum t, const char *s)
{
    GLuint h = glCreateShader(t);
    glShaderSource(h, 1, &s, 0);
    glCompileShader(h);
    return h;
}
/* a frame of w x h: the clear (8-bit values), a square of side n at x, y in colour q (0 or 255 each) */
static void frame(int w, int h, const unsigned char c[4], int x, int y, int n, const unsigned char q[4])
{
    glViewport(0, 0, w, h);
    glDisable(GL_SCISSOR_TEST);
    glClearColor(c[0] / 255.0f, c[1] / 255.0f, c[2] / 255.0f, c[3] / 255.0f);
    glClear(GL_COLOR_BUFFER_BIT);
    const float x0 = 2.0f * x / w - 1, y0 = 2.0f * y / h - 1, x1 = 2.0f * (x + n) / w - 1, y1 = 2.0f * (y + n) / h - 1;
    const float v[] = {x0, y0, x1, y0, x0, y1, x1, y1};
    glUniform4f(at_color, q[0] / 255.0f, q[1] / 255.0f, q[2] / 255.0f, q[3] / 255.0f);
    glVertexAttribPointer(0, 2, GL_FLOAT, 0, 0, v);
    glEnableVertexAttribArray(0);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
}
/* 0, or the case's first wrong pixel reported */
static int check(const char *name, int f, int w, int h, const unsigned char c[4], int x, int y, int n,
                 const unsigned char q[4])
{
    glReadPixels(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, px);
    for (int j = 0; j < h; j++)
        for (int i = 0; i < w; i++) {
            const unsigned char *p = px + 4 * (j * w + i),
                                *want = i >= x && i < x + n && j >= y && j < y + n ? q : c;
            if (memcmp(p, want, 4)) {
                printf("case %s bad: frame %d, pixel %d %d is %d %d %d %d, not %d %d %d %d\n", name, f, i, j, p[0],
                       p[1], p[2], p[3], want[0], want[1], want[2], want[3]);
                return 1;
            }
        }
    return 0;
}
static GLuint target(GLuint *tex, const void *data)
{
    GLuint fb;
    glGenTextures(1, tex);
    glBindTexture(GL_TEXTURE_2D, *tex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, S, S, 0, GL_RGBA, GL_UNSIGNED_BYTE, data);
    glGenFramebuffers(1, &fb);
    glBindFramebuffer(GL_FRAMEBUFFER, fb);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, *tex, 0);
    return fb;
}
int main(void)
{
    static const unsigned char A[4] = {51, 102, 153, 255}, B[4] = {200, 30, 90, 255}, R[4] = {255, 0, 0, 255},
                               G[4] = {0, 255, 0, 255};
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    const EGLint ca[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8,
                         EGL_ALPHA_SIZE, 8, EGL_NONE},
                 sa[] = {EGL_WIDTH, W, EGL_HEIGHT, H, EGL_NONE}, xa[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    EGLint n;
    EGLConfig g;
    if (!eglInitialize(d, 0, 0) || !eglChooseConfig(d, ca, &g, 1, &n) || !n)
        return 1;
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLSurface s = eglCreatePbufferSurface(d, g, sa);
    eglMakeCurrent(d, s, s, eglCreateContext(d, g, EGL_NO_CONTEXT, xa));
    prog = glCreateProgram();
    glAttachShader(prog, sh(GL_VERTEX_SHADER, "attribute vec4 a; void main() { gl_Position = a; }"));
    glAttachShader(prog, sh(GL_FRAGMENT_SHADER, "precision mediump float; uniform vec4 c; "
                                                "void main() { gl_FragColor = c; }"));
    glBindAttribLocation(prog, 0, "a");
    glLinkProgram(prog);
    glUseProgram(prog);
    at_color = glGetUniformLocation(prog, "c");
    int bad;

    /* the window: a square that moves; the tiles it left must be the clear's again */
    bad = 0;
    for (int f = 0; f < 10 && !bad; f++) {
        frame(W, H, A, 13 + 37 * f % (W - 24), 7 + 23 * f % (H - 24), 24, R);
        bad = check("moving", f, W, H, A, 13 + 37 * f % (W - 24), 7 + 23 * f % (H - 24), 24, R);
        eglSwapBuffers(d, s);
    }
    if (!bad)
        printf("case moving ok\n");

    /* the window: the clear's colour changes from frame to frame */
    bad = 0;
    for (int f = 0; f < 6 && !bad; f++) {
        frame(W, H, f / 2 & 1 ? B : A, 100, 60, 30, G);
        bad = check("colours", f, W, H, f / 2 & 1 ? B : A, 100, 60, 30, G);
        eglSwapBuffers(d, s);
    }
    if (!bad)
        printf("case colours ok\n");

    /* the window: the square where it was, frame after frame (the signatures find its tiles in memory), then moved */
    bad = 0;
    for (int f = 0; f < 6 && !bad; f++) {
        frame(W, H, A, f < 5 ? 150 : 40, 100, 40, G);
        bad = check("still", f, W, H, A, f < 5 ? 150 : 40, 100, 40, G);
        eglSwapBuffers(d, s);
    }
    if (!bad)
        printf("case still ok\n");

    /* the window: a clear of whole tiles in another colour in one frame, and the clear's colour there in the next */
    bad = 0;
    for (int f = 0; f < 4 && !bad; f++) {
        frame(W, H, A, 200, 150, 20, R);
        if (f == 1) {
            glEnable(GL_SCISSOR_TEST);
            glScissor(32, 64, 96, 64);
            glClearColor(B[0] / 255.0f, B[1] / 255.0f, B[2] / 255.0f, 1);
            glClear(GL_COLOR_BUFFER_BIT);
            glDisable(GL_SCISSOR_TEST);
            glReadPixels(0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, px);
            if (memcmp(px + 4 * (64 * W + 32), B, 4) || memcmp(px + 4 * (127 * W + 127), B, 4) ||
                memcmp(px + 4 * (128 * W + 128), A, 4)) {
                printf("case scissor bad: frame 1, the scissored clear\n");
                bad = 1;
            }
        } else
            bad = check("scissor", f, W, H, A, 200, 150, 20, R);
        eglSwapBuffers(d, s);
    }
    if (!bad)
        printf("case scissor ok\n");

    /* a texture as the target: the CPU writes into it between frames (glTexSubImage2D) */
    static unsigned char junk[S * S * 4];
    for (int i = 0; i < S * S * 4; i++)
        junk[i] = (unsigned char)(i * 7 + 3);
    GLuint tex, fb = target(&tex, NULL);
    bad = 0;
    for (int f = 0; f < 6 && !bad; f++) {
        frame(S, S, A, 70, 70, 16, G);
        bad = check("written", f, S, S, A, 70, 70, 16, G);
        glBindTexture(GL_TEXTURE_2D, tex);
        glTexSubImage2D(GL_TEXTURE_2D, 0, 20 * f % 64, 9 * f % 64, 48, 40, GL_RGBA, GL_UNSIGNED_BYTE, junk);
    }
    if (!bad)
        printf("case written ok\n");

    /* the target deleted and another of the same size made, with other contents (or 0s, which the CPU does not write
       through GL): its memory may be the same */
    bad = 0;
    for (int f = 0; f < 4 && !bad; f++) {
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glDeleteFramebuffers(1, &fb);
        glDeleteTextures(1, &tex);
        glFinish();
        fb = target(&tex, f & 1 ? junk : NULL);
        frame(S, S, A, 10, 90, 16, R);
        bad = check("again", f, S, S, A, 10, 90, 16, R);
        frame(S, S, A, 90, 10, 16, R);
        bad = bad || check("again", f, S, S, A, 90, 10, 16, R);
    }
    if (!bad)
        printf("case again ok\n");
    return 0;
}
