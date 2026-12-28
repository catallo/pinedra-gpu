// SPDX-License-Identifier: GPL-3.0-only
/* upload_order.c - An upload to a texture between two draws that sample it: the first draw has to show the old texels, the
 * second the new ones, also where the first is still waiting in the driver when the upload comes (PND_ES2_TILES=1 writes
 * the client's memory straight into the texture). Nine formats, each with a whole upload by glTexSubImage2D and by
 * glTexImage2D, a rectangle of whole tiles and one across tiles. The reference is the same with a glFinish() and a read
 * before the upload. Prints a line for each and returns 1 if one is wrong. */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define MUST(x)                                                                                                        \
    do {                                                                                                               \
        if (!(x)) {                                                                                                    \
            fprintf(stderr, "line %d: %s gl %x\n", __LINE__, #x, glGetError());                                        \
            exit(9);                                                                                                   \
        }                                                                                                              \
    } while (0)
enum { S = 256 };
static const struct {
    const char *n;
    GLenum f, t;
    int b;
} F[] = {{"rgba", GL_RGBA, GL_UNSIGNED_BYTE, 4},
         {"bgra", GL_BGRA_EXT, GL_UNSIGNED_BYTE, 4},
         {"565", GL_RGB, GL_UNSIGNED_SHORT_5_6_5, 2},
         {"4444", GL_RGBA, GL_UNSIGNED_SHORT_4_4_4_4, 2},
         {"5551", GL_RGBA, GL_UNSIGNED_SHORT_5_5_5_1, 2},
         {"l", GL_LUMINANCE, GL_UNSIGNED_BYTE, 1},
         {"a", GL_ALPHA, GL_UNSIGNED_BYTE, 1},
         {"la", GL_LUMINANCE_ALPHA, GL_UNSIGNED_BYTE, 2},
         {"rgb", GL_RGB, GL_UNSIGNED_BYTE, 3}};
static GLuint sh(GLenum t, const char *s)
{
    GLuint x = glCreateShader(t);
    GLint ok;
    glShaderSource(x, 1, &s, 0);
    glCompileShader(x);
    glGetShaderiv(x, GL_COMPILE_STATUS, &ok);
    MUST(ok);
    return x;
}
int main(void)
{
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLint n;
    EGLConfig cf;
    EGLint ca[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8,
                   EGL_GREEN_SIZE,   8,               EGL_BLUE_SIZE,       8,                  EGL_ALPHA_SIZE, 8, EGL_NONE};
    EGLint sa[] = {EGL_WIDTH, S, EGL_HEIGHT, S, EGL_NONE}, xa[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    MUST(eglInitialize(d, 0, 0) && eglChooseConfig(d, ca, &cf, 1, &n) && n);
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLSurface s = eglCreatePbufferSurface(d, cf, sa);
    EGLContext c = eglCreateContext(d, cf, 0, xa);
    MUST(eglMakeCurrent(d, s, s, c));
    GLuint p = glCreateProgram();
    glAttachShader(p, sh(GL_VERTEX_SHADER, "attribute vec2 a;varying highp vec2 t;"
                                           "void main(){t=a*.5+.5;gl_Position=vec4(a,0.,1.);}"));
    glAttachShader(p, sh(GL_FRAGMENT_SHADER, "precision highp float;uniform sampler2D i;varying highp vec2 t;"
                                             "void main(){gl_FragColor=texture2D(i,t);}"));
    glBindAttribLocation(p, 0, "a");
    glLinkProgram(p);
    glUseProgram(p);
    static const float q[] = {-1, -1, 1, -1, -1, 1, 1, 1};
    glVertexAttribPointer(0, 2, GL_FLOAT, 0, 0, q);
    glEnableVertexAttribArray(0);
    glDisable(GL_DITHER);
    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    static uint8_t a[2][S * S * 4], ref[S * S * 4], got[S * S * 4];
    int bad = 0, all = 0;
    srand(5);
    for (int k = 0; k < 2; k++)
        for (size_t i = 0; i < sizeof a[0]; i++)
            a[k][i] = rand() >> 7;
    for (unsigned f = 0; f < sizeof F / sizeof *F; f++)
        for (int kind = 0; kind < 4; kind++) {
            /* 0 whole by glTexSubImage2D, 1 by glTexImage2D, 2 a rectangle of whole tiles, 3 one across tiles */
            const int x = kind == 2 ? 16 : kind == 3 ? 13 : 0, y = kind == 2 ? 32 : kind == 3 ? 7 : 0;
            const int rw = kind == 2 ? 64 : kind == 3 ? 101 : S, rh = kind == 2 ? 64 : kind == 3 ? 77 : S;
            for (int run = 0; run < 2; run++) { /* 0 the reference */
                GLuint t;
                glGenTextures(1, &t);
                glBindTexture(GL_TEXTURE_2D, t);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
                glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
                glTexImage2D(GL_TEXTURE_2D, 0, F[f].f, S, S, 0, F[f].f, F[f].t, a[0]);
                glViewport(0, 0, S, S);
                glDisable(GL_SCISSOR_TEST);
                glClearColor(.2, .4, .6, .8);
                glClear(GL_COLOR_BUFFER_BIT);
                glEnable(GL_SCISSOR_TEST);
                glScissor(0, 0, S, S / 2);
                glDrawArrays(GL_TRIANGLE_STRIP, 0, 4); /* the lower half: the old texels */
                if (!run) {
                    glFinish();
                    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, ref);
                }
                uint8_t *src = malloc(rw * rh * F[f].b);
                memcpy(src, a[1], rw * rh * F[f].b);
                if (kind == 1)
                    glTexImage2D(GL_TEXTURE_2D, 0, F[f].f, S, S, 0, F[f].f, F[f].t, src);
                else
                    glTexSubImage2D(GL_TEXTURE_2D, 0, x, y, rw, rh, F[f].f, F[f].t, src);
                memset(src, 0x55, rw * rh * F[f].b); /* the client's memory is its own again */
                free(src);
                glScissor(0, S / 2, S, S / 2);
                glDrawArrays(GL_TRIANGLE_STRIP, 0, 4); /* the upper half: the new ones */
                glScissor(0, 0, S, S / 4);             /* and the texture's changed part over the lowest quarter */
                glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
                glReadPixels(0, 0, S, S, GL_RGBA, GL_UNSIGNED_BYTE, run ? got : ref);
                MUST(!glGetError());
                glDeleteTextures(1, &t);
            }
            all++;
            uint32_t hash = 2166136261u;
            int diff = 0;
            for (int i = 0; i < S * S * 4; i++) {
                hash = (hash ^ got[i]) * 16777619u;
                diff += got[i] != ref[i];
            }
            printf("%s %d %08x%s\n", F[f].n, kind, hash, diff ? " WRONG" : "");
            bad += diff != 0;
        }
    printf("%d of %d wrong\n", bad, all);
    return bad != 0;
}
