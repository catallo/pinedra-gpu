// SPDX-License-Identifier: GPL-3.0-only
/* alpha.c - The alpha of an RGB texture is 1 whichever way it was written, though the ES2 driver's programs no longer
 * set it: the driver keeps the fourth byte of B8G8R8X8, and of RGB565 drawn to, at 255 (mf_alpha_255()). Each case
 * writes an RGB texture one way, draws its alpha into an RGBA target and prints "case NAME A" with the alpha read
 * back; run.sh wants 255. The last cases are about alphas that the programs must still give. */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <stdio.h>
enum { N = 64 };
static GLuint sh(GLenum t, const char *s)
{
    GLuint h = glCreateShader(t);
    glShaderSource(h, 1, &s, 0);
    glCompileShader(h);
    return h;
}
static GLuint prog(const char *fs)
{
    GLuint p = glCreateProgram();
    glAttachShader(p, sh(GL_VERTEX_SHADER, "attribute vec4 a; varying vec2 v; void main() { gl_Position = a; "
                                           "v = a.xy * 0.5 + 0.5; }"));
    glAttachShader(p, sh(GL_FRAGMENT_SHADER, fs));
    glBindAttribLocation(p, 0, "a");
    glLinkProgram(p);
    return p;
}
static void full(void)
{
    const float p[] = {-1, -1, 1, -1, -1, 1, 1, 1};
    glVertexAttribPointer(0, 2, GL_FLOAT, 0, 0, p);
    glEnableVertexAttribArray(0);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
}
static GLuint target(GLenum f, GLenum type, GLuint *tex)
{
    GLuint fb;
    glGenTextures(1, tex);
    glBindTexture(GL_TEXTURE_2D, *tex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexImage2D(GL_TEXTURE_2D, 0, f, N, N, 0, f, type, 0);
    glGenFramebuffers(1, &fb);
    glBindFramebuffer(GL_FRAMEBUFFER, fb);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, *tex, 0);
    return fb;
}
static GLuint out, see; /* an RGBA target, and the program that draws a texture's alpha into it */
static void show(const char *name, GLuint tex)
{
    unsigned char px[4];
    glBindFramebuffer(GL_FRAMEBUFFER, out);
    glViewport(0, 0, N, N);
    glUseProgram(see);
    glBindTexture(GL_TEXTURE_2D, tex);
    glClearColor(0, 0, 0, 0);
    glClear(GL_COLOR_BUFFER_BIT);
    full();
    glReadPixels(N / 2, N / 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
    printf("case %s %d\n", name, px[0]);
}
int main(void)
{
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    const EGLint ca[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8,
                         EGL_NONE},
                 sa[] = {EGL_WIDTH, N, EGL_HEIGHT, N, EGL_NONE}, xa[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    EGLint n;
    EGLConfig g;
    if (!eglInitialize(d, 0, 0) || !eglChooseConfig(d, ca, &g, 1, &n) || !n)
        return 1;
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLSurface s = eglCreatePbufferSurface(d, g, sa);
    eglMakeCurrent(d, s, s, eglCreateContext(d, g, EGL_NO_CONTEXT, xa));
    GLuint rgba;
    out = target(GL_RGBA, GL_UNSIGNED_BYTE, &rgba);
    see = prog("precision highp float; varying vec2 v; uniform sampler2D s; "
               "void main() { gl_FragColor = vec4(texture2D(s, v).a); }");
    const GLuint dim = prog("precision highp float; void main() { gl_FragColor = vec4(0.5, 0.5, 0.5, 0.25); }");
    static unsigned char texels[N * N * 3];
    GLuint t;
    /* uploaded */
    glGenTextures(1, &t);
    glBindTexture(GL_TEXTURE_2D, t);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGB, N, N, 0, GL_RGB, GL_UNSIGNED_BYTE, texels);
    show("uploaded", t);
    /* mipmaps made by the driver, the smallest sampled */
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST_MIPMAP_NEAREST);
    glGenerateMipmap(GL_TEXTURE_2D);
    show("mipmaps", t);
    /* drawn after a clear whose alpha is 0, by a program whose alpha is 0.25 */
    GLuint fb = target(GL_RGB, GL_UNSIGNED_BYTE, &t);
    glViewport(0, 0, N, N);
    glClearColor(0.1f, 0.2f, 0.3f, 0);
    glClear(GL_COLOR_BUFFER_BIT);
    glUseProgram(dim);
    full();
    show("cleared_and_drawn", t);
    /* drawn without a clear after glDiscardFramebufferEXT: the frame is not loaded */
    glBindFramebuffer(GL_FRAMEBUFFER, fb);
    const GLenum att = GL_COLOR_ATTACHMENT0;
    ((PFNGLDISCARDFRAMEBUFFEREXTPROC)eglGetProcAddress("glDiscardFramebufferEXT"))(GL_FRAMEBUFFER, 1, &att);
    glUseProgram(dim);
    const float p[] = {-1, -1, 0, -1, -1, 0}; /* a corner only: the middle is never drawn */
    glVertexAttribPointer(0, 2, GL_FLOAT, 0, 0, p);
    glEnableVertexAttribArray(0);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    show("discarded_then_drawn", t);
    /* blended into, with an alpha that would make the destination's alpha 0.25 */
    glBindFramebuffer(GL_FRAMEBUFFER, fb);
    glEnable(GL_BLEND);
    glBlendFunc(GL_ONE, GL_ZERO);
    glUseProgram(dim);
    full();
    glDisable(GL_BLEND);
    show("blended", t);
    /* RGB565 drawn to, which the GPU holds in 32 bits meanwhile */
    target(GL_RGB, GL_UNSIGNED_SHORT_5_6_5, &t);
    glViewport(0, 0, N, N);
    glClearColor(0.1f, 0.2f, 0.3f, 0);
    glClear(GL_COLOR_BUFFER_BIT);
    glUseProgram(dim);
    full();
    show("rgb565_drawn", t);
    /* copied from an RGBA picture whose alpha is 0.25 */
    glBindFramebuffer(GL_FRAMEBUFFER, out);
    glClearColor(0.5f, 0.5f, 0.5f, 0.25f);
    glClear(GL_COLOR_BUFFER_BIT);
    glGenTextures(1, &t);
    glBindTexture(GL_TEXTURE_2D, t);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glCopyTexImage2D(GL_TEXTURE_2D, 0, GL_RGB, 0, 0, N, N, 0);
    show("copied", t);
    /* the other way round: alphas that the programs must still give, though their last two instructions are often one.
       Green over nothing, blended by its alpha of 1 into a target without alpha: the green */
    const GLuint green = prog("precision highp float; uniform vec4 c; void main() { gl_FragColor = c; }");
    glUseProgram(green);
    glUniform4f(glGetUniformLocation(green, "c"), 0, 1, 0, 1);
    for (int k = 0; k < 2; k++) {
        target(GL_RGB, GL_UNSIGNED_BYTE, &t);
        glViewport(0, 0, N, N);
        glClearColor(0, k, 0, 0);
        glClear(GL_COLOR_BUFFER_BIT);
        glEnable(GL_BLEND);
        glBlendFunc(k ? GL_ZERO : GL_SRC_ALPHA, k ? GL_SRC_ALPHA : GL_ONE_MINUS_SRC_ALPHA);
        glUseProgram(green);
        full();
        glDisable(GL_BLEND);
        unsigned char px[4];
        glReadPixels(N / 2, N / 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
        printf("case %s %d\n", k ? "blend_destination" : "blend_source", px[1]);
    }
    /* a texel's r, g and b times a colour, and the colour's alpha of 1: not times the texel's, which is 0.25 */
    const GLuint times = prog("precision highp float; varying vec2 v; uniform sampler2D s; uniform vec4 c; "
                              "void main() { gl_FragColor = vec4(texture2D(s, v).rgb * c.rgb, c.a); }");
    GLuint quarter;
    target(GL_RGBA, GL_UNSIGNED_BYTE, &quarter);
    glClearColor(1, 1, 1, 0.25f);
    glClear(GL_COLOR_BUFFER_BIT);
    target(GL_RGBA, GL_UNSIGNED_BYTE, &t);
    glViewport(0, 0, N, N);
    glUseProgram(times);
    glUniform4f(glGetUniformLocation(times, "c"), 0.5f, 0.5f, 0.5f, 1);
    glBindTexture(GL_TEXTURE_2D, quarter);
    full();
    show("colour_alpha", t);
    return 0;
}
