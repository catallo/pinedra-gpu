// SPDX-License-Identifier: GPL-3.0-only
/* stream.c - Mesa's upload buffers, whose memory the driver uses again (mf_resource.c): stream OUT_DIR
 * draws 6 pictures of 60 strips each from the program's own arrays, 3 MB a picture, which Mesa copies into such buffers, and
 * changes the arrays right after each draw. Memory that is used again too early shows as strips of a wrong place or colour.
 * Writes OUT_DIR/fNN.rgba, 320 x 240; run.sh compares them with those of PND_ES2_SPARE=0, every byte. */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <stdio.h>
#include <stdlib.h>
enum { W = 320, H = 240, STRIPS = 60, V = 2200 };
static float a[V][6];
static unsigned char px[W * H * 4];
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
int main(int argc, char **argv)
{
    static const EGLint ca[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8,
                                EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_NONE},
                        sa[] = {EGL_WIDTH, W, EGL_HEIGHT, H, EGL_NONE}, xa[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLConfig g;
    EGLint n;
    if (argc < 2 || !eglInitialize(d, 0, 0) || !eglChooseConfig(d, ca, &g, 1, &n) || !n)
        return 1;
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLSurface s = eglCreatePbufferSurface(d, g, sa);
    EGLContext x = eglCreateContext(d, g, EGL_NO_CONTEXT, xa);
    eglMakeCurrent(d, s, s, x);
    GLuint p = glCreateProgram();
    glAttachShader(p, shader(GL_VERTEX_SHADER, "attribute vec2 p; attribute vec4 c; varying vec4 k; uniform vec4 u; void main() { gl_Position = vec4(p + u.xy, 0.0, 1.0); k = c * u.z; }"));
    glAttachShader(p, shader(GL_FRAGMENT_SHADER, "precision mediump float; varying vec4 k; uniform vec4 v; void main() { gl_FragColor = k + v; }"));
    glBindAttribLocation(p, 0, "p");
    glBindAttribLocation(p, 1, "c");
    glLinkProgram(p);
    glUseProgram(p);
    for (int k = 0; k < 2; k++)
        glEnableVertexAttribArray(k);
    glVertexAttribPointer(0, 2, GL_FLOAT, 0, sizeof *a, a[0]);
    glVertexAttribPointer(1, 4, GL_FLOAT, 0, sizeof *a, a[0] + 2);
    for (int f = 0; f < 6; f++) {
        glClear(GL_COLOR_BUFFER_BIT);
        for (int r = 0; r < STRIPS; r++) {
            for (int k = 0; k < V; k++) {
                const float v[6] = {k / 2 * 2.f / (V / 2 - 1) - 1, (r + (k & 1)) * 2.f / STRIPS - 1, (r * 37 + f * 11) % 64 / 63.f,
                                    (k + f * 100) % V / (float)V, (r + f) % 5 / 4.f, 1};
                for (int i = 0; i < 6; i++)
                    a[k][i] = v[i];
            }
            glUniform4f(glGetUniformLocation(p, "u"), 0.01f * (r % 3), 0, 1 - 0.01f * r, 0);
            glUniform4f(glGetUniformLocation(p, "v"), 0, 0.1f * (r % 4), 0, 0);
            glDrawArrays(GL_TRIANGLE_STRIP, 0, V);
        }
        if (f & 1)
            glFlush();
        glReadPixels(0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, px);
        char name[512];
        snprintf(name, sizeof name, "%s/f%02d.rgba", argv[1], f);
        FILE *o = fopen(name, "wb");
        if (!o || fwrite(px, 1, sizeof px, o) != sizeof px || fclose(o))
            return 1;
    }
    if (glGetError())
        return 1;
    eglMakeCurrent(d, 0, 0, 0);
    eglDestroyContext(d, x);
    eglTerminate(d);
    return 0;
}
