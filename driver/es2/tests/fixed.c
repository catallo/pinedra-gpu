// SPDX-License-Identifier: GPL-3.0-only
/* fixed.c - The fixed functions of desktop OpenGL: what Mesa leaves out since the state did not change (hook.py) must be
 * what really did not. Random sequences of state changes, each followed by a draw (also glDrawPixels and glBitmap); the
 * last draw's picture must be, in every byte, that of a new context which makes the same changes and only the last draw,
 * so that it has nothing from before to keep. fixed [SEQUENCES [FIRST]] */
#include <EGL/egl.h>
#include <GL/gl.h>
#include <GL/glext.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
enum { W = 64, H = 64, TEXTURES = 16, STEPS = 12 };
#define CALLS(X) \
    X(void, Enable, (GLenum)) X(void, Disable, (GLenum)) X(void, BindTexture, (GLenum, GLuint)) \
    X(void, ActiveTexture, (GLenum)) X(void, ClientActiveTexture, (GLenum)) X(void, TexEnvi, (GLenum, GLenum, GLint)) \
    X(void, TexEnvf, (GLenum, GLenum, GLfloat)) X(void, TexEnvfv, (GLenum, GLenum, const GLfloat *)) \
    X(void, TexImage2D, (GLenum, GLint, GLint, GLsizei, GLsizei, GLint, GLenum, GLenum, const void *)) \
    X(void, TexParameteri, (GLenum, GLenum, GLint)) X(void, GenTextures, (GLsizei, GLuint *)) \
    X(void, Fogi, (GLenum, GLint)) X(void, Fogfv, (GLenum, const GLfloat *)) X(void, AlphaFunc, (GLenum, GLfloat)) \
    X(void, Lightfv, (GLenum, GLenum, const GLfloat *)) X(void, LightModeli, (GLenum, GLint)) \
    X(void, Materialfv, (GLenum, GLenum, const GLfloat *)) X(void, TexGeni, (GLenum, GLenum, GLint)) \
    X(void, PushAttrib, (GLbitfield)) X(void, PopAttrib, (void)) X(void, RasterPos2f, (GLfloat, GLfloat)) \
    X(void, DrawPixels, (GLsizei, GLsizei, GLenum, GLenum, const void *)) X(void, BlendFunc, (GLenum, GLenum)) \
    X(void, Bitmap, (GLsizei, GLsizei, GLfloat, GLfloat, GLfloat, GLfloat, const GLubyte *)) \
    X(void, ShadeModel, (GLenum)) X(void, CullFace, (GLenum)) X(void, PointSize, (GLfloat)) \
    X(void, MatrixMode, (GLenum)) X(void, LoadIdentity, (void)) X(void, Rotatef, (GLfloat, GLfloat, GLfloat, GLfloat)) \
    X(void, VertexPointer, (GLint, GLenum, GLsizei, const void *)) X(void, NormalPointer, (GLenum, GLsizei, const void *)) \
    X(void, ColorPointer, (GLint, GLenum, GLsizei, const void *)) X(void, Color4f, (GLfloat, GLfloat, GLfloat, GLfloat)) \
    X(void, TexCoordPointer, (GLint, GLenum, GLsizei, const void *)) X(void, EnableClientState, (GLenum)) \
    X(void, DisableClientState, (GLenum)) X(void, DrawArrays, (GLenum, GLint, GLsizei)) X(void, Clear, (GLbitfield)) \
    X(void, ReadPixels, (GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, void *)) X(GLuint, CreateShader, (GLenum)) \
    X(void, ShaderSource, (GLuint, GLsizei, const GLchar *const *, const GLint *)) X(void, CompileShader, (GLuint)) \
    X(GLuint, CreateProgram, (void)) X(void, AttachShader, (GLuint, GLuint)) X(void, LinkProgram, (GLuint)) \
    X(void, UseProgram, (GLuint))
#define DECLARE(r, n, a) static r(*p##n) a;
CALLS(DECLARE)
static unsigned seed;
static GLuint tex[TEXTURES], prog[3];
static float pos[4][4], nrm[4][3], crd[2][4][4];
static unsigned char col[4][4];
static unsigned rnd(unsigned n)
{
    seed = seed * 1103515245u + 12345u;
    return (seed >> 16) % n;
}
static float unit(void) { return rnd(256) / 255.0f; }
static GLenum any(const GLenum *of, unsigned n) { return of[rnd(n)]; }
#define ANY(...) any((const GLenum[]){__VA_ARGS__}, sizeof((GLenum[]){__VA_ARGS__}) / sizeof(GLenum))
static void toggle(GLenum e) { rnd(2) ? pEnable(e) : pDisable(e); }
static GLuint shader(GLenum kind, const char *s)
{
    GLuint h = pCreateShader(kind);
    pShaderSource(h, 1, &s, 0);
    pCompileShader(h);
    return h;
}
/* the textures (of all formats that the texture environment tells apart), programs and arrays: the same in each context */
static void objects(void)
{
    static const GLenum format[8] = {GL_RGBA, GL_RGB, GL_LUMINANCE, GL_ALPHA, GL_LUMINANCE_ALPHA, GL_INTENSITY, GL_DEPTH_COMPONENT, GL_RGBA};
    const char *vs[2] = {
        "void main() { gl_Position = ftransform(); gl_FrontColor = gl_Color; gl_TexCoord[0] = gl_MultiTexCoord0; }",
        "void main() { gl_Position = ftransform(); gl_FrontColor = gl_Color.bgra; gl_TexCoord[0] = gl_MultiTexCoord0;"
        " gl_TexCoord[1] = gl_MultiTexCoord1; }"};
    const char *fs = "uniform sampler2D s; void main() { gl_FragColor = texture2D(s, gl_TexCoord[0].xy) * 0.5 + gl_Color * 0.5; }";
    static unsigned char px[32 * 32 * 4];
    seed = 1;
    pGenTextures(TEXTURES, tex);
    for (int i = 0; i < TEXTURES; i++) {
        const bool depth = format[i % 8] == GL_DEPTH_COMPONENT;
        const GLenum filter = ANY(GL_LINEAR, GL_NEAREST);
        for (unsigned k = 0; k < sizeof px; k++)
            px[k] = rnd(256);
        pBindTexture(GL_TEXTURE_2D, tex[i]);
        if (!depth) /* levels, for GL_TEXTURE_LOD_BIAS */
            pTexParameteri(GL_TEXTURE_2D, GL_GENERATE_MIPMAP, GL_TRUE);
        pTexImage2D(GL_TEXTURE_2D, 0, format[i % 8], 32, 32, 0, depth ? GL_DEPTH_COMPONENT : GL_RGBA,
                    depth ? GL_UNSIGNED_SHORT : GL_UNSIGNED_BYTE, px);
        pTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, depth ? filter : ANY(GL_LINEAR_MIPMAP_NEAREST, GL_NEAREST_MIPMAP_NEAREST, GL_LINEAR));
        pTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, filter);
        pTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, ANY(GL_REPEAT, GL_CLAMP_TO_EDGE));
    }
    for (int i = 0; i < 3; i++) { /* both shaders, a vertex shader alone, a fragment shader alone */
        prog[i] = pCreateProgram();
        if (i < 2)
            pAttachShader(prog[i], shader(GL_VERTEX_SHADER, vs[i]));
        if (i != 1)
            pAttachShader(prog[i], shader(GL_FRAGMENT_SHADER, fs));
        pLinkProgram(prog[i]);
    }
    pVertexPointer(4, GL_FLOAT, 0, pos);
    pNormalPointer(GL_FLOAT, 0, nrm);
    pColorPointer(4, GL_UNSIGNED_BYTE, 0, col);
    for (int i = 1; i >= 0; i--) {
        pClientActiveTexture(GL_TEXTURE0 + i);
        pTexCoordPointer(4, GL_FLOAT, 0, crd[i]);
        pEnableClientState(GL_TEXTURE_COORD_ARRAY);
    }
    pEnableClientState(GL_VERTEX_ARRAY);
    pEnable(GL_TEXTURE_2D);
}
/* one change; saved: how many glPushAttrib are open. draw: glDrawPixels and glBitmap draw */
static void change(int *saved, bool draw)
{
    const GLfloat v[4] = {unit(), unit(), unit(), unit()};
    const unsigned u = rnd(2), what = rnd(28);
    static unsigned char px[16 * 16 * 4];
    GLenum e;
    pActiveTexture(GL_TEXTURE0 + u);
    pClientActiveTexture(GL_TEXTURE0 + u);
    switch (what) {
    default: pBindTexture(GL_TEXTURE_2D, tex[rnd(TEXTURES)]); break;
    case 0: rnd(4) ? pEnable(GL_TEXTURE_2D) : pDisable(GL_TEXTURE_2D); break;
    case 1:
    case 2: pTexEnvi(GL_TEXTURE_ENV, GL_TEXTURE_ENV_MODE, ANY(GL_MODULATE, GL_REPLACE, GL_DECAL, GL_ADD, GL_BLEND, GL_COMBINE)); break;
    case 3: pTexEnvi(GL_TEXTURE_ENV, ANY(GL_COMBINE_RGB, GL_COMBINE_ALPHA), ANY(GL_REPLACE, GL_MODULATE, GL_ADD, GL_INTERPOLATE)); break;
    case 4: pTexEnvi(GL_TEXTURE_ENV, ANY(GL_SOURCE0_RGB, GL_SOURCE1_RGB), ANY(GL_TEXTURE, GL_CONSTANT, GL_PRIMARY_COLOR, GL_PREVIOUS)); break;
    case 5: pTexEnvfv(GL_TEXTURE_ENV, GL_TEXTURE_ENV_COLOR, v), pTexEnvf(GL_TEXTURE_ENV, GL_RGB_SCALE, 1 << rnd(3)); break;
    case 6: toggle(GL_FOG), pFogi(GL_FOG_MODE, ANY(GL_LINEAR, GL_EXP)), pFogfv(GL_FOG_COLOR, v); break;
    case 7: toggle(GL_LIGHTING); break;
    case 8: e = GL_LIGHT0 + rnd(2), toggle(e), pLightfv(e, GL_DIFFUSE, v), pLightfv(e, GL_POSITION, v); break;
    case 9: pLightModeli(GL_LIGHT_MODEL_TWO_SIDE, rnd(2)), pMaterialfv(GL_FRONT_AND_BACK, GL_SPECULAR, v); break;
    case 10: pLightModeli(GL_LIGHT_MODEL_COLOR_CONTROL, ANY(GL_SEPARATE_SPECULAR_COLOR, GL_SINGLE_COLOR)); break;
    case 11: pTexGeni(GL_S, GL_TEXTURE_GEN_MODE, ANY(GL_SPHERE_MAP, GL_EYE_LINEAR)), toggle(GL_TEXTURE_GEN_S); break;
    case 12:
        pMatrixMode(GL_TEXTURE);
        rnd(2) ? pLoadIdentity() : pRotatef(rnd(360), 0, 0, 1);
        pMatrixMode(GL_MODELVIEW);
        break;
    case 13: /* not the current values, which an array's draw leaves undefined, nor the lights, which Mesa does not always restore */
        if (*saved < 8)
            pPushAttrib(ANY(GL_TEXTURE_BIT, GL_ENABLE_BIT, GL_TEXTURE_BIT | GL_ENABLE_BIT | GL_FOG_BIT | GL_COLOR_BUFFER_BIT | GL_POLYGON_BIT)), ++*saved;
        break;
    case 14: if (*saved) pPopAttrib(), --*saved; break;
    case 15:
        for (unsigned i = 0; i < sizeof px; i++)
            px[i] = rnd(256);
        pRasterPos2f(-v[0], -v[1]);
        e = rnd(2);
        if (draw && e)
            pDrawPixels(16, 16, GL_RGBA, GL_UNSIGNED_BYTE, px);
        else if (draw)
            pBitmap(32, 16, 0, 0, 0, 0, px);
        break;
    case 16: toggle(GL_BLEND), pBlendFunc(ANY(GL_SRC_ALPHA, GL_ONE), ANY(GL_ONE_MINUS_SRC_ALPHA, GL_ONE)); break;
    case 17: toggle(GL_ALPHA_TEST), pAlphaFunc(GL_GREATER, v[0] / 2); break;
    case 18: pShadeModel(ANY(GL_FLAT, GL_SMOOTH)), pCullFace(ANY(GL_FRONT, GL_BACK)), rnd(4) ? pDisable(GL_CULL_FACE) : pEnable(GL_CULL_FACE); break;
    case 19: e = ANY(GL_COLOR_ARRAY, GL_NORMAL_ARRAY, GL_TEXTURE_COORD_ARRAY), rnd(3) ? pEnableClientState(e) : pDisableClientState(e); break;
    case 20: pUseProgram(rnd(2) ? 0 : prog[rnd(3)]); break;
    case 21:
        pTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_COMPARE_MODE, ANY(GL_COMPARE_R_TO_TEXTURE, GL_NONE));
        pTexParameteri(GL_TEXTURE_2D, GL_DEPTH_TEXTURE_MODE, ANY(GL_ALPHA, GL_INTENSITY, GL_LUMINANCE));
        break;
    case 22: pTexEnvf(GL_TEXTURE_FILTER_CONTROL, GL_TEXTURE_LOD_BIAS, rnd(4) ? 0 : 1.5f), toggle(GL_TEXTURE_CUBE_MAP_SEAMLESS); break;
    case 23: pTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, ANY(GL_LINEAR, GL_NEAREST)), pColor4f(v[0], v[1], v[2], v[3]), pPointSize(1 + rnd(30)); break;
    }
}
/* the sequence s, with all its draws or only the last */
static void sequence(int s, bool all, unsigned char *out)
{
    int saved = 0;
    objects();
    seed = s + 1000;
    for (int step = 1; step <= STEPS; step++) {
        for (int n = 1 + rnd(4); n; n--)
            change(&saved, all);
        for (int i = 0; i < 4; i++) {
            pos[i][0] = (i & 1 ? 0.9f : -0.9f) + unit() * 0.1f, pos[i][1] = (i & 2 ? 0.9f : -0.9f) + unit() * 0.1f;
            pos[i][2] = unit() - 0.5f, pos[i][3] = 1;
            for (int k = 0; k < 4; k++) {
                if (k < 3)
                    nrm[i][k] = unit() * 2 - 1;
                col[i][k] = 64 + rnd(192);
                crd[0][i][k] = k < 3 ? unit() * 2 : 1, crd[1][i][k] = k < 3 ? unit() * 2 : 1;
            }
        }
        const GLenum mode = rnd(6) ? GL_TRIANGLE_STRIP : GL_POINTS;
        if (step == STEPS)
            pClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
        if (all || step == STEPS)
            pDrawArrays(mode, 0, 4);
    }
    pReadPixels(0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, out);
}
int main(int argc, char **argv)
{
    static unsigned char a[W * H * 4], b[W * H * 4];
    const EGLint ca[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT, EGL_DEPTH_SIZE, 16, EGL_RED_SIZE, 8, EGL_NONE};
    const EGLint pa[] = {EGL_WIDTH, W, EGL_HEIGHT, H, EGL_NONE};
    const int n = argc > 1 ? atoi(argv[1]) : 300, first = argc > 2 ? atoi(argv[2]) : 0;
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLConfig g;
    EGLint k = 0;
    int differ = 0, drawn = 0;
    if (!eglInitialize(d, 0, 0) || !eglBindAPI(EGL_OPENGL_API) || !eglChooseConfig(d, ca, &g, 1, &k) || !k)
        return puts("no configuration for OpenGL"), 1;
    EGLSurface s = eglCreatePbufferSurface(d, g, pa);
#define FIND(r, n, a) \
    if (!(p##n = (r(*) a)eglGetProcAddress("gl" #n))) \
        return puts("no gl" #n), 1;
    CALLS(FIND)
    for (int i = first; i < first + n; i++) {
        for (int only = 0; only < 2; only++) {
            EGLContext c = eglCreateContext(d, g, EGL_NO_CONTEXT, 0);
            if (!eglMakeCurrent(d, s, s, c))
                return puts("no context"), 1;
            sequence(i, !only, only ? b : a);
            eglMakeCurrent(d, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
            eglDestroyContext(d, c);
        }
        if (memcmp(a, b, sizeof a))
            printf("sequence %d differs\n", i), differ++;
        for (unsigned q = 4; q < sizeof b; q++)
            if (b[q] != b[q % 4]) {
                drawn++;
                break;
            }
    }
    printf("%d sequences, %d with a picture, %d differ\n", n, drawn, differ);
    return differ || drawn < n / 2;
}
