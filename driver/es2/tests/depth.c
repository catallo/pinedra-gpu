// SPDX-License-Identifier: GPL-3.0-only
/* depth.c - When the ES2 driver keeps and loads depth and stencil (PND_ES2_TRACE=1 says it for each frame of the core):
 * not for a buffer whose stencil was never used and whose depth was cleared, not after glDiscardFramebufferEXT, not
 * for a test that always passes and writes nothing, not at the swap. Each "case NAME |WANT" line is followed by the
 * frame's trace line; run.sh compares them. On a PC the swap ends the program (scaler.c), after the driver's line. */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <stdio.h>
#include <unistd.h>
static GLuint sh(GLenum t, const char *s) { GLuint h = glCreateShader(t); glShaderSource(h, 1, &s, 0); glCompileShader(h); return h; }
static void tri(void) {
    const float p[] = {-1, -1, 0.2f, 1, -1, 0.2f, 0, 1, 0.2f};
    glVertexAttribPointer(0, 3, GL_FLOAT, 0, 0, p); glEnableVertexAttribArray(0); glDrawArrays(GL_TRIANGLES, 0, 3);
}
int main(void) {
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    const EGLint ca[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8,
                         EGL_DEPTH_SIZE, 24, EGL_STENCIL_SIZE, 8, EGL_NONE},
                 sa[] = {EGL_WIDTH, 64, EGL_HEIGHT, 64, EGL_NONE}, xa[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    EGLint n; EGLConfig g;
    if (!eglInitialize(d, 0, 0) || !eglChooseConfig(d, ca, &g, 1, &n) || !n) return 1;
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLSurface s = eglCreatePbufferSurface(d, g, sa);
    eglMakeCurrent(d, s, s, eglCreateContext(d, g, EGL_NO_CONTEXT, xa));
    GLuint p = glCreateProgram();
    glAttachShader(p, sh(GL_VERTEX_SHADER, "attribute vec4 a; void main() { gl_Position = a; }"));
    glAttachShader(p, sh(GL_FRAGMENT_SHADER, "void main() { gl_FragColor = vec4(1.0); }"));
    glBindAttribLocation(p, 0, "a"); glLinkProgram(p); glUseProgram(p);
    glEnable(GL_DEPTH_TEST);
    /* an FBO with depth and stencil */
    GLuint fb, tex, rb; unsigned char px[4];
    glGenFramebuffers(1, &fb); glBindFramebuffer(GL_FRAMEBUFFER, fb);
    glGenTextures(1, &tex); glBindTexture(GL_TEXTURE_2D, tex);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 64, 64, 0, GL_RGBA, GL_UNSIGNED_BYTE, 0);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
    glGenRenderbuffers(1, &rb); glBindRenderbuffer(GL_RENDERBUFFER, rb);
    glRenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH24_STENCIL8_OES, 64, 64);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, rb);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_STENCIL_ATTACHMENT, GL_RENDERBUFFER, rb);
    fprintf(stderr, "case fbo_depth_only_clear_d24s8 |kept \n");
    glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT); tri();
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
    fprintf(stderr, "case fbo_draw_then_discard |loaded \n");
    glClear(GL_COLOR_BUFFER_BIT); tri();
    const GLenum att[] = {GL_DEPTH_ATTACHMENT, GL_STENCIL_ATTACHMENT};
    ((PFNGLDISCARDFRAMEBUFFEREXTPROC)eglGetProcAddress("glDiscardFramebufferEXT"))(GL_FRAMEBUFFER, 2, att);
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
    fprintf(stderr, "case fbo_after_discard |kept \n");
    glClear(GL_COLOR_BUFFER_BIT); tri();
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
    fprintf(stderr, "case depth_always_no_write |\n");
    glClear(GL_COLOR_BUFFER_BIT); glDepthFunc(GL_ALWAYS); glDepthMask(GL_FALSE); tri();
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
    glDepthFunc(GL_LESS); glDepthMask(GL_TRUE);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    fprintf(stderr, "case window_swap |\n");
    glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT); tri();
    fflush(stderr);
    eglSwapBuffers(d, s);
    return 0;
}
