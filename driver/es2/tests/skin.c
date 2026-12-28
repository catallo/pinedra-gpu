// SPDX-License-Identifier: GPL-3.0-only
/* A skinned model as OpenCE draws it, seen by a moving camera: skin OUT_DIR. Each vertex takes two bones, three rows of a
 * uniform array each, whose number is an attribute * a uniform + 0.001, and blends them by a weight; the programs end with
 * a selection on w. mf_verts.c sorts the vertices by their bones, so that the GPU can run them (PND_ES2_VERTS). The bones
 * bend from picture to picture. Every tenth picture changes the numbers' scale and with it the bones that they mean; the
 * model is before the camera, partly beside the view, behind the eye, and through the near plane. 60 pictures, 160 x 120,
 * for compare.py.
 *   skin OUT_DIR many: 80 pairs of bones, more than the GPU's groups; far: numbers beyond the array */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
enum { W = 160, H = 120, RINGS = 81, SIDES = 16, V = RINGS * SIDES, I = (RINGS - 1) * SIDES * 6, BONES = 10 };
struct v { float p[3], w; unsigned char bone[4], c[4]; float n[3]; };
static struct v model[V];
static unsigned short idx[I];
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
static void mul(float *o, const float *a, const float *b)
{
    for (int c = 0; c < 4; c++)
        for (int r = 0; r < 4; r++) {
            o[4 * c + r] = 0;
            for (int k = 0; k < 4; k++)
                o[4 * c + r] += a[4 * k + r] * b[4 * c + k];
        }
}
int main(int argc, char **argv)
{
    static const EGLint ca[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8,
                                EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_DEPTH_SIZE, 24, EGL_NONE},
                        sa[] = {EGL_WIDTH, W, EGL_HEIGHT, H, EGL_NONE}, xa[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLConfig g;
    EGLint n;
    GLuint b[2];
    if (argc < 2 || !eglInitialize(d, 0, 0) || !eglChooseConfig(d, ca, &g, 1, &n) || !n)
        return 1;
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLSurface s = eglCreatePbufferSurface(d, g, sa);
    EGLContext x = eglCreateContext(d, g, EGL_NO_CONTEXT, xa);
    eglMakeCurrent(d, s, s, x);
    const int many = argc > 2 && *argv[2] == 'm', far = argc > 2 && *argv[2] == 'f';
    GLuint p = glCreateProgram();
    glAttachShader(p, shader(GL_VERTEX_SHADER,
        "attribute vec4 p; attribute vec2 w, bone; attribute vec4 c; attribute vec3 n; varying vec4 k; varying vec2 u; varying float fog;"
        "uniform vec4 b[40]; uniform vec4 m[4], scale, clip_scale, clip_offset, light;"
        "void main() { int a0; vec2 r = bone.xy * scale.w; a0 = int(floor(r.x + 0.001));"
        "  vec4 x = w.x * b[a0 + 2], y = w.x * b[a0 + 3], z = w.x * b[a0 + 4];"
        "  a0 = int(floor(r.y + 0.001)); float o = 1.0 - w.x;"
        "  x = o * b[a0 + 2] + x; y = o * b[a0 + 3] + y; z = o * b[a0 + 4] + z;"
        "  vec3 q = vec3(dot(p.xyz, x.xyz) + x.w, dot(p.xyz, y.xyz) + y.w, dot(p.xyz, z.xyz) + z.w);"
        "  vec3 e = normalize(vec3(dot(n, x.xyz), dot(n, y.xyz), dot(n, z.xyz)));"
        "  vec4 at = vec4(dot(q, m[0].xyz) + m[0].w, dot(q, m[1].xyz) + m[1].w, dot(q, m[2].xyz) + m[2].w, dot(q, m[3].xyz) + m[3].w);"
        "  gl_Position = at.w != 0.0 ? vec4(at.xyz * clip_scale.xyz + at.w * clip_offset.xyz, at.w) : vec4(0.0, 0.0, 0.0, -1.0);"
        "  k = clamp(c * (0.5 + 0.5 * dot(e, light.xyz)), 0.0, 1.0); u = n.xy * 0.5 + 0.5; fog = clamp(at.w * 0.05, 0.0, 1.0); }"));
    glAttachShader(p, shader(GL_FRAGMENT_SHADER, "precision mediump float; varying vec4 k; varying vec2 u; varying float fog; void main() { "
                                                 "gl_FragColor = vec4(mix(k.rgb + 0.1 * u.xyx, vec3(0.4), fog), 1.0); }"));
    const char *const name[] = {"p", "w", "bone", "c", "n"};
    for (int k = 0; k < 5; k++)
        glBindAttribLocation(p, k, name[k]);
    glLinkProgram(p);
    glUseProgram(p);
    /* a tube along x, its bones one after another */
    for (int r = 0; r < RINGS; r++)
        for (int k = 0; k < SIDES; k++) {
            const float a = k * 6.2831853f / SIDES, at = r * (BONES - 1.001f) / (RINGS - 1), f = at - (int)at;
            struct v *v = &model[r * SIDES + k];
            *v = (struct v){{r * 6.f / (RINGS - 1) - 3, 0.6f * cosf(a), 0.6f * sinf(a)}, 0,
                            {(int)at * 3, (int)at * 3 + 3, 0, 0}, {120 + 100 * cosf(a), 60 + r * 2, 255 - r * 2, 255}, {0, cosf(a), sinf(a)}};
            /* a third each: the first bone alone, both, both with a number of 8 bits for the weight */
            v->w = f < 0.33f ? 1 : f < 0.66f ? 1 - f : (int)((1 - f) * 255) / 255.f;
            if (many) { /* most pairs of bones, 0 to 9 */
                v->bone[0] = r % 10 * 3;
                v->bone[1] = r / 9 * 3;
            }
            if (far && r > 70)
                v->bone[1] = 200;
        }
    for (int r = 0, j = 0; r < RINGS - 1; r++)
        for (int k = 0; k < SIDES; k++) {
            const int q = r * SIDES + k, e = r * SIDES + (k + 1) % SIDES, t[6] = {q, e, q + SIDES, e, e + SIDES, q + SIDES};
            for (int i = 0; i < 6; i++)
                idx[j++] = t[i];
        }
    glGenBuffers(2, b);
    glBindBuffer(GL_ARRAY_BUFFER, b[0]);
    glBufferData(GL_ARRAY_BUFFER, sizeof model, model, GL_STATIC_DRAW);
    glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, b[1]);
    glBufferData(GL_ELEMENT_ARRAY_BUFFER, sizeof idx, idx, GL_STATIC_DRAW);
    for (int k = 0; k < 5; k++)
        glEnableVertexAttribArray(k);
    glVertexAttribPointer(0, 3, GL_FLOAT, 0, sizeof(struct v), (void *)0);
    glVertexAttribPointer(1, 1, GL_FLOAT, 0, sizeof(struct v), (void *)12);
    glVertexAttribPointer(2, 2, GL_UNSIGNED_BYTE, 1, sizeof(struct v), (void *)16); /* / 255, as the Xbox's */
    glVertexAttribPointer(3, 4, GL_UNSIGNED_BYTE, 1, sizeof(struct v), (void *)20);
    glVertexAttribPointer(4, 3, GL_FLOAT, 0, sizeof(struct v), (void *)24);
    glViewport(0, 0, W, H);
    glEnable(GL_DEPTH_TEST);
    for (int f = 0; f < 60; f++) {
        float bone[40][4] = {{0}}, m[4][4], M[16];
        for (int k = 0; k < BONES; k++) { /* each turned about z at its place, more towards the end */
            const float a = 0.12f * (k - 4.5f) * sinf(f * 0.5f), c = cosf(a), i = sinf(a), at = k * 6.f / (BONES - 1) - 3;
            const float R[3][4] = {{c, -i, 0, at - c * at}, {i, c, 0, -i * at + 0.1f * sinf(f + k)}, {0, 0, 1, 0}};
            memcpy(bone[2 + 3 * k], R, sizeof R);
        }
        const float a = f * 0.4f, c = cosf(a), i = sinf(a), z = 0.1f, l = 40, q = 1.5f,
                    away[] = {-6, -4, -9, -1.5f, 5, -0.5f, -20, -3}, side[] = {0, 3, 0, 0.5f, 0, 0, 14, -30},
                    P[16] = {q * H / W, 0, 0, 0, 0, q, 0, 0, 0, 0, (l + z) / (z - l), -1, 0, 0, 2 * l * z / (z - l), 0},
                    T[16] = {c, 0, i, 0, 0, 1, 0, 0, -i, 0, c, 0, side[f % 8], 0.2f, away[f % 8], 1};
        mul(M, P, T);
        for (int r = 0; r < 4; r++)
            for (int k = 0; k < 4; k++)
                m[r][k] = M[4 * k + r];
        glUniform4fv(glGetUniformLocation(p, "b"), 40, bone[0]);
        glUniform4fv(glGetUniformLocation(p, "m"), 4, m[0]);
        glUniform4f(glGetUniformLocation(p, "scale"), 0, 0, 0, f % 10 == 9 ? 255.f / 3 : 254.99f); /* 3 * k, or k: other rows */
        glUniform4f(glGetUniformLocation(p, "clip_scale"), 0.95f, 0.95f, 1, 0);
        glUniform4f(glGetUniformLocation(p, "clip_offset"), 0.02f, 0, 0, 0);
        glUniform4f(glGetUniformLocation(p, "light"), 0.5f, 0.7f, 0.5f, 0);
        glClearColor(0.1f, 0.2f, 0.3f, 1);
        glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
        glDrawElements(GL_TRIANGLES, I, GL_UNSIGNED_SHORT, 0);
        glReadPixels(0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, px);
        char file[512];
        snprintf(file, sizeof file, "%s/f%02d.rgba", argv[1], f);
        FILE *o = fopen(file, "wb");
        if (!o || fwrite(px, 1, sizeof px, o) != sizeof px || fclose(o))
            return 1;
    }
    if (glGetError())
        return 1;
    eglMakeCurrent(d, 0, 0, 0);
    eglDestroyContext(d, x);
    return 0;
}
