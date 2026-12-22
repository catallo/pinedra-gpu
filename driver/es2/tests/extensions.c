// SPDX-License-Identifier: GPL-3.0-only
/* extensions.c - What the core cannot do has no name in the extension string (hook.py takes them out of Mesa's table),
 * on OpenGL ES 2.0 and desktop OpenGL 2.1: 3D textures, a depth of the program's own, a border colour. Prints
 * "case CONTEXT NAME absent" or "named" for each, and "case CONTEXT version ok" or "wrong": the versions stay. On ES a
 * shader's macros of the names count too ("macro"). run.sh wants 18 cases, none "named", "macro" or "wrong". */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <stdio.h>
#include <string.h>
static const char *const NAME[] = {
    "GL_ARB_texture_border_clamp", "GL_EXT_frag_depth", "GL_EXT_texture3D", "GL_EXT_texture_border_clamp",
    "GL_KHR_texture_compression_astc_sliced_3d", "GL_OES_texture_3D", "GL_OES_texture_border_clamp",
    "GL_SGIS_texture_border_clamp",
};
static int named(const char *all, const char *name)
{
    const size_t n = strlen(name);
    for (const char *p = all; (p = strstr(p, name)); p += n)
        if ((p == all || p[-1] == ' ') && (p[n] == ' ' || !p[n]))
            return 1;
    return 0;
}
static int macro(const char *name)
{
    char s[200];
    const char *src = s;
    GLint ok = 0;
    snprintf(s, sizeof s, "#ifdef %s\n#error there\n#endif\nvoid main() { gl_FragColor = vec4(1.0); }\n", name);
    GLuint h = glCreateShader(GL_FRAGMENT_SHADER);
    glShaderSource(h, 1, &src, 0);
    glCompileShader(h);
    glGetShaderiv(h, GL_COMPILE_STATUS, &ok);
    glDeleteShader(h);
    return !ok;
}
int main(void)
{
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    eglInitialize(d, 0, 0);
    for (int es = 0; es < 2; es++) {
        const EGLint want[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE,
                               es ? EGL_OPENGL_ES2_BIT : EGL_OPENGL_BIT, EGL_NONE};
        const EGLint size[] = {EGL_WIDTH, 16, EGL_HEIGHT, 16, EGL_NONE}, es2[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
        const char *c = es ? "es2" : "gl2";
        EGLConfig config;
        EGLint n;
        eglBindAPI(es ? EGL_OPENGL_ES_API : EGL_OPENGL_API);
        if (!eglChooseConfig(d, want, &config, 1, &n) || n < 1)
            return 1;
        EGLSurface s = eglCreatePbufferSurface(d, config, size);
        if (!eglMakeCurrent(d, s, s, eglCreateContext(d, config, EGL_NO_CONTEXT, es ? es2 : 0)))
            return 1;
        const char *all = (const char *)glGetString(GL_EXTENSIONS);
        const char *v = (const char *)glGetString(GL_VERSION), *starts = es ? "OpenGL ES 2.0 " : "2.1 ";
        printf("case %s version %s\n", c, strncmp(v, starts, strlen(starts)) ? "wrong" : "ok");
        for (unsigned i = 0; i < sizeof NAME / sizeof *NAME; i++)
            printf("case %s %s %s\n", c, NAME[i], named(all, NAME[i]) ? "named" : es && macro(NAME[i]) ? "macro" : "absent");
    }
    return 0;
}
