// SPDX-License-Identifier: GPL-3.0-only
/* PND_ES2_SCALER=1: which pictures the driver leaves to the core's scaler. Each case draws one triangle into a small
 * texture and then that texture into the window. PND_ES2_STATS=1 makes the driver say how many triangles each picture
 * took: 1 if the window's frame was left out, more if it was drawn. scaler [CASE]: on a PC one case at a time, since
 * Mesa's surfaceless platform has nowhere to show a picture there and ends the program at the first. */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
enum { W = 160, H = 120 };
static GLuint shader(GLenum t, const char *s)
{
    GLuint h = glCreateShader(t);
    glShaderSource(h, 1, &s, 0);
    glCompileShader(h);
    return h;
}
static GLuint prog(const char *fs)
{
    GLuint p = glCreateProgram();
    glAttachShader(p, shader(GL_VERTEX_SHADER, "attribute vec4 p; attribute vec2 a; attribute vec4 c; varying vec2 v; "
                                               "varying vec4 k; void main() { gl_Position = p; v = a; k = c; }"));
    glAttachShader(p, shader(GL_FRAGMENT_SHADER, fs));
    glBindAttribLocation(p, 0, "p");
    glBindAttribLocation(p, 1, "a");
    glBindAttribLocation(p, 2, "c");
    glLinkProgram(p);
    return p;
}
static void quad(float x0, float y0, float x1, float y1, float s0, float t0, float s1, float t1)
{
    const float p[] = {x0, y0, x1, y0, x0, y1, x1, y1}, a[] = {s0, t0, s1, t0, s0, t1, s1, t1};
    glVertexAttribPointer(0, 2, GL_FLOAT, 0, 0, p);
    glVertexAttribPointer(1, 2, GL_FLOAT, 0, 0, a);
    glEnableVertexAttribArray(0);
    glEnableVertexAttribArray(1);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
}
/* a window's first row in memory is its top, a texture's is t = 0: only a texture drawn top down is the picture */
#define FULL quad(-1, -1, 1, 1, 0, 1, 1, 0)
#define T "precision highp float; varying vec2 v; varying vec4 k; uniform sampler2D s; void main() { gl_FragColor = "
enum {
    PLAIN, WHITE, BLENDED, SAME_SIZE, DEPTH, /* these are left to the scaler */
    TINTED, SWAPPED, UPRIGHT, MOVED, PART, TWICE, LINEAR, UNEVEN, GREY_BLEND, ADDED_HUD, NO_CLEAR, MASKED, SCISSORED,
    CLEARED_AFTER, DEPTH_NEAR, SMALL_VIEWPORT, MESH_BEFORE, MESH_AFTER, CASES
};
static const char *NAME[] = {"plain", "white", "blended", "same_size", "depth", "tinted", "swapped", "upright", "moved",
                             "part", "twice", "linear", "uneven", "grey_blend", "added_hud", "no_clear", "masked",
                             "scissored", "cleared_after", "depth_near", "small_viewport", "mesh_before", "mesh_after"};
/* 32 triangles from a buffer object, over a part of the window: with PND_ES2_VERTS=2 the GPU shades their vertices */
static void mesh(void)
{
    float p[96][2];
    for (int i = 0; i < 96; i++) {
        const int q = i / 6, k = i % 6, x = k == 1 || k == 2 || k == 4, y = k == 2 || k == 4 || k == 5;
        p[i][0] = -.8f + .1f * (q + x), p[i][1] = -.5f + .7f * y;
    }
    GLuint b;
    glGenBuffers(1, &b);
    glBindBuffer(GL_ARRAY_BUFFER, b);
    glBufferData(GL_ARRAY_BUFFER, sizeof p, p, GL_STATIC_DRAW);
    glVertexAttribPointer(0, 2, GL_FLOAT, 0, 0, 0);
    glVertexAttribPointer(1, 2, GL_FLOAT, 0, 0, 0);
    glEnableVertexAttribArray(0);
    glEnableVertexAttribArray(1);
    glDrawArrays(GL_TRIANGLES, 0, 96);
    glBindBuffer(GL_ARRAY_BUFFER, 0);
}
static void gone(int s) /* at the swap on a PC, see above */
{
    _exit(0);
}
int main(int argc, char **argv)
{
    if (argc > 1)
        signal(SIGSEGV, gone);
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    const EGLint ca[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8,
                         EGL_ALPHA_SIZE, 8, EGL_DEPTH_SIZE, 24, EGL_STENCIL_SIZE, 8, EGL_NONE},
                 sa[] = {EGL_WIDTH, W, EGL_HEIGHT, H, EGL_NONE}, xa[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    EGLint n;
    EGLConfig g;
    if (!eglInitialize(d, 0, 0) || !eglChooseConfig(d, ca, &g, 1, &n) || !n)
        return 1;
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLSurface s = eglCreatePbufferSurface(d, g, sa);
    eglMakeCurrent(d, s, s, eglCreateContext(d, g, EGL_NO_CONTEXT, xa));
    const GLuint flat = prog("precision highp float; varying vec2 v; void main() { gl_FragColor = vec4(v, 0.5, 1.0); }"),
                 copy = prog(T "texture2D(s, v); }"), tint = prog(T "texture2D(s, v) * k; }"),
                 swap = prog(T "texture2D(s, v).bgra; }");
    for (int round = 0; round < 2; round++)
        for (int i = 0; i < CASES; i++) {
            if (argc > 1 && strcmp(argv[1], NAME[i]))
                continue;
            const int w = i == SAME_SIZE ? W : i == UNEVEN ? W / 4 : W / 2, h = i == SAME_SIZE ? H : H / 2;
            GLuint t, f;
            glGenTextures(1, &t);
            glBindTexture(GL_TEXTURE_2D, t);
            glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, 0);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, i == LINEAR ? GL_LINEAR : GL_NEAREST);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, i == LINEAR ? GL_LINEAR : GL_NEAREST);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
            glGenFramebuffers(1, &f);
            glBindFramebuffer(GL_FRAMEBUFFER, f);
            glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, t, 0);
            glViewport(0, 0, w, h);
            glClearColor(.1, .2, .3, 1);
            glClear(GL_COLOR_BUFFER_BIT);
            glUseProgram(flat);
            const float p[] = {-.5, -.5, .5, -.5, 0, .5}, a[] = {0, 0, 1, 0, 0, 1};
            glVertexAttribPointer(0, 2, GL_FLOAT, 0, 0, p);
            glVertexAttribPointer(1, 2, GL_FLOAT, 0, 0, a);
            glEnableVertexAttribArray(0);
            glEnableVertexAttribArray(1);
            glDrawArrays(GL_TRIANGLES, 0, 3);
            glBindFramebuffer(GL_FRAMEBUFFER, 0);
            glViewport(0, 0, W, H);
            const float grey = i == GREY_BLEND ? .5 : 0;
            glClearColor(grey, grey, grey, 1);
            glClearDepthf(i == DEPTH_NEAR ? .25 : 1);
            if (i != NO_CLEAR)
                glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT);
            if (i == MESH_BEFORE) {
                glUseProgram(flat);
                mesh();
            }
            glUseProgram(i == TINTED || i == WHITE ? tint : i == SWAPPED ? swap : copy);
            glVertexAttrib4f(2, 1, i == TINTED ? .5 : 1, 1, 1);
            if (i == DEPTH || i == DEPTH_NEAR) {
                glEnable(GL_DEPTH_TEST);
                glDepthFunc(GL_LEQUAL);
            }
            if (i == BLENDED || i == GREY_BLEND) {
                glEnable(GL_BLEND);
                glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
            }
            if (i == MASKED)
                glColorMask(1, 0, 1, 1);
            if (i == SCISSORED) {
                glEnable(GL_SCISSOR_TEST);
                glScissor(0, 0, W - 1, H);
            }
            if (i == SMALL_VIEWPORT)
                glViewport(0, 0, W - 8, H);
            if (i == UPRIGHT)
                quad(-1, -1, 1, 1, 0, 0, 1, 1);
            else if (i == MOVED)
                quad(-1, -1, 1, 1, 1.f / w, 1, 1 + 1.f / w, 0);
            else if (i == PART)
                quad(-1, -1, 1, .5, 0, 1, 1, 0);
            else if (i == TWICE)
                quad(-1, -1, 1, 1, 0, .5, .5, 0);
            else
                FULL;
            if (i == ADDED_HUD) {
                glUseProgram(flat);
                quad(-.9, .5, -.5, .9, 0, 0, 1, 1);
            }
            if (i == MESH_AFTER) {
                glUseProgram(flat);
                mesh();
            }
            glDisable(GL_SCISSOR_TEST);
            if (i == CLEARED_AFTER) {
                glEnable(GL_SCISSOR_TEST);
                glScissor(3, 3, 9, 9);
                glClear(GL_COLOR_BUFFER_BIT);
                glDisable(GL_SCISSOR_TEST);
            }
            glColorMask(1, 1, 1, 1);
            glDisable(GL_DEPTH_TEST);
            glDisable(GL_BLEND);
            const GLenum e = glGetError();
            if (e) {
                fprintf(stderr, "case %s: GL error %x\n", NAME[i], e);
                return 1;
            }
            fprintf(stderr, "case %s %s\n", NAME[i], i <= DEPTH ? "scaler" : "drawn");
            eglSwapBuffers(d, s);
            glDeleteFramebuffers(1, &f);
            glDeleteTextures(1, &t);
        }
    /* The same texture as every picture, on the core only: from the second on its frame's end waits for the swap and shows
     * it, so a picture is one part (PND_ES2_STATS=1). The first, and one that is read before the swap, are shown by a frame of
     * their own, which counts with the next picture */
    GLuint t, f;
    glGenTextures(1, &t);
    glBindTexture(GL_TEXTURE_2D, t);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, W / 2, H / 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, 0);
    glGenFramebuffers(1, &f);
    int bad = 0;
    for (int i = 0; argc < 2 && i < 12; i++) {
        const int read = i == 4 || i == 9;
        unsigned char q[4] = {0};
        glBindFramebuffer(GL_FRAMEBUFFER, f);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, t, 0);
        glViewport(0, 0, W / 2, H / 2);
        glClearColor(i / 15.f, 0, 1, 1);
        glClear(GL_COLOR_BUFFER_BIT);
        glUseProgram(flat);
        quad(-.5, -.5, .5, .5, 1, 0, 1, 0); /* red */
        if (read) {
            glReadPixels(W / 4, H / 4, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, q);
            bad += q[0] != 255 || q[1] || q[3] != 255;
            glReadPixels(1, 1, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, q);
            bad += q[0] != 17 * i || q[1] || q[2] != 255;
        }
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glViewport(0, 0, W, H);
        glClearColor(0, 0, 0, 1);
        glClear(GL_COLOR_BUFFER_BIT);
        glUseProgram(copy);
        FULL;
        fprintf(stderr, "same %d: %s\n", i, i == 1 || i == 5 || i == 10 ? "2 parts" : "1 parts");
        eglSwapBuffers(d, s);
        glBindFramebuffer(GL_FRAMEBUFFER, f); /* what was shown is still there */
        glReadPixels(1, 1, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, q);
        bad += q[0] != 17 * i || q[1] || q[2] != 255;
    }
    fprintf(stderr, "same: %d pixels wrong\n", bad);
    return bad;
}
