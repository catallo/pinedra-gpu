// SPDX-License-Identifier: GPL-3.0-only
/* Buffers that change in part, and what of their draws the GPU's vertices (mf_verts.c) notice: pages CASE OUT_DIR.
 * Two meshes far apart in one buffer object, eight pictures; a change must show in the picture it is made for.
 *   still   nothing changes
 *   sub     from picture 4 on, glBufferSubData() moves the second mesh each time
 *   other   the same to bytes that no draw reads, in the page after the first mesh
 *   edge    the first mesh's last vertex alone, picture 4
 *   index   the second mesh's indices, picture 4
 *   map     all bytes anew in picture 1 while a draw waits, a change through glMapBufferOES() in picture 5 (with
 *           PND_ES2_THREAD=1 the buffer has new memory from the first and Mesa makes the second through another resource)
 *   whole   new storage and contents in picture 4
 * Writes OUT_DIR/fNN.rgba, 128 x 128, for compare.py. */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
enum { N = 128, Q = 12, V = (Q + 1) * (Q + 1), I = Q * Q * 6, FAR = 400000, ROOM = 4 << 20 };
struct v { float p[3]; unsigned char c[4]; };
static unsigned char px[N * N * 4];
static struct v mesh[2][V];
static unsigned short idx[2][I];
static GLuint shader(GLenum t, const char *s)
{
    GLuint h = glCreateShader(t);
    GLint ok;
    glShaderSource(h, 1, &s, 0);
    glCompileShader(h);
    glGetShaderiv(h, GL_COMPILE_STATUS, &ok);
    if (!ok)
        exit(1);
    return h;
}
static void make(int k, float dx)
{
    for (int y = 0; y <= Q; y++)
        for (int x = 0; x <= Q; x++)
            mesh[k][y * (Q + 1) + x] = (struct v){{x * 0.7f / Q - 0.8f + k * 0.85f + dx, y * 1.4f / Q - 0.7f, 0.1f * k},
                                                  {k * 200, x * 20, y * 20, 255}};
    for (int y = 0, n = 0; y < Q; y++)
        for (int x = 0; x < Q; x++) {
            const int a = y * (Q + 1) + x, q[6] = {a, a + 1, a + Q + 1, a + 1, a + Q + 2, a + Q + 1};
            for (int j = 0; j < 6; j++)
                idx[k][n++] = q[j];
        }
}
int main(int argc, char **argv)
{
    static const EGLint ca[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8,
                                EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_DEPTH_SIZE, 24, EGL_NONE},
                        sa[] = {EGL_WIDTH, N, EGL_HEIGHT, N, EGL_NONE}, xa[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLConfig g;
    EGLint n;
    GLuint b[2];
    if (argc < 3 || !eglInitialize(d, 0, 0) || !eglChooseConfig(d, ca, &g, 1, &n) || !n)
        return 1;
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLSurface s = eglCreatePbufferSurface(d, g, sa);
    EGLContext x = eglCreateContext(d, g, EGL_NO_CONTEXT, xa);
    eglMakeCurrent(d, s, s, x);
    PFNGLMAPBUFFEROESPROC map = (PFNGLMAPBUFFEROESPROC)eglGetProcAddress("glMapBufferOES");
    PFNGLUNMAPBUFFEROESPROC unmap = (PFNGLUNMAPBUFFEROESPROC)eglGetProcAddress("glUnmapBufferOES");
    const char *w = argv[1];
    GLuint p = glCreateProgram();
    glAttachShader(p, shader(GL_VERTEX_SHADER, "attribute vec3 p; attribute vec4 c; uniform mat4 m; varying vec4 k; "
                                               "void main() { gl_Position = m * vec4(p, 1.0); k = c; }"));
    glAttachShader(p, shader(GL_FRAGMENT_SHADER, "precision mediump float; varying vec4 k; void main() { gl_FragColor = k; }"));
    glBindAttribLocation(p, 0, "p");
    glBindAttribLocation(p, 1, "c");
    glLinkProgram(p);
    glUseProgram(p);
    const float M[16] = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
    glUniformMatrix4fv(glGetUniformLocation(p, "m"), 1, 0, M);
    glGenBuffers(2, b);
    glBindBuffer(GL_ARRAY_BUFFER, b[0]);
    glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, b[1]);
    glBufferData(GL_ARRAY_BUFFER, ROOM, 0, GL_DYNAMIC_DRAW);
    glBufferData(GL_ELEMENT_ARRAY_BUFFER, ROOM, 0, GL_DYNAMIC_DRAW);
    glEnableVertexAttribArray(0);
    glEnableVertexAttribArray(1);
    glEnable(GL_DEPTH_TEST);
    glViewport(0, 0, N, N);
    for (int f = 0; f < 8; f++) {
        const int is[] = {!strcmp(w, "sub"), !strcmp(w, "other"), !strcmp(w, "edge"), !strcmp(w, "index"), !strcmp(w, "map"),
                          !strcmp(w, "whole")};
        const int fresh = !f || (is[4] && f == 1) || (is[5] && f == 4);
        if (fresh) {
            make(0, 0);
            make(1, is[5] && f == 4 ? 0.1f : 0);
            if (f) { /* while a draw that reads it waits: else Mesa keeps the memory */
                glDrawElements(GL_TRIANGLES, I, GL_UNSIGNED_SHORT, (void *)(size_t)FAR);
                if (is[4])
                    glBufferSubData(GL_ARRAY_BUFFER, 0, ROOM, calloc(1, ROOM));
                else
                    glBufferData(GL_ARRAY_BUFFER, ROOM, 0, GL_DYNAMIC_DRAW);
            }
            for (int k = 0; k < 2; k++) {
                glBufferSubData(GL_ARRAY_BUFFER, k * FAR * 8, sizeof mesh[k], mesh[k]);
                glBufferSubData(GL_ELEMENT_ARRAY_BUFFER, k * FAR, sizeof idx[k], idx[k]);
            }
        }
        if (is[0] && f >= 4) {
            make(1, 0.03f * (f - 3));
            glBufferSubData(GL_ARRAY_BUFFER, FAR * 8, sizeof mesh[1], mesh[1]);
        }
        if (is[1] && f >= 4)
            glBufferSubData(GL_ARRAY_BUFFER, 8192, 16, mesh[1]);
        if (is[2] && f == 4) {
            mesh[0][V - 1].p[1] = 0.95f;
            glBufferSubData(GL_ARRAY_BUFFER, (V - 1) * sizeof(struct v), sizeof(struct v), &mesh[0][V - 1]);
        }
        if (is[3] && f == 4) {
            for (int k = 0; k < I / 2; k++)
                idx[1][k] = 0;
            glBufferSubData(GL_ELEMENT_ARRAY_BUFFER, FAR, sizeof idx[1], idx[1]);
        }
        if (is[4] && f == 5) {
            char *q = map(GL_ARRAY_BUFFER, GL_WRITE_ONLY_OES);
            make(1, 0.12f);
            if (!q)
                return 1;
            memcpy(q + FAR * 8, mesh[1], sizeof mesh[1]);
            unmap(GL_ARRAY_BUFFER);
        }
        glClearColor(0.1f, 0.2f, 0.3f, 1);
        glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
        for (int k = 0; k < 2; k++) {
            glVertexAttribPointer(0, 3, GL_FLOAT, 0, sizeof(struct v), (void *)(size_t)(k * FAR * 8));
            glVertexAttribPointer(1, 4, GL_UNSIGNED_BYTE, 1, sizeof(struct v), (void *)(size_t)(k * FAR * 8 + 12));
            glDrawElements(GL_TRIANGLES, I, GL_UNSIGNED_SHORT, (void *)(size_t)(k * FAR));
        }
        glReadPixels(0, 0, N, N, GL_RGBA, GL_UNSIGNED_BYTE, px);
        char name[512];
        snprintf(name, sizeof name, "%s/f%02d.rgba", argv[2], f);
        FILE *o = fopen(name, "wb");
        if (!o || fwrite(px, 1, sizeof px, o) != sizeof px || fclose(o))
            return 1;
    }
    if (glGetError())
        return 1;
    eglMakeCurrent(d, 0, 0, 0);
    eglDestroyContext(d, x);
    return 0;
}
