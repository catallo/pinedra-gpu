// SPDX-License-Identifier: GPL-3.0-only
/* equal.c - Passes that must agree in depth, with vertices shaded by the GPU (PND_ES2_VERTS, mf_verts.c): equal CASE OUT_DIR
 * draws 12 pictures of two bumpy sheets, A and B, turning. Each writes its depth; a second pass over A, with other
 * programs and GL_EQUAL, lights it. If the passes' positions are not the same to the last bit, A is full of holes.
 *   none    no second pass: both sheets are the GPU's in all pictures
 *   passes  the second pass from the first picture on, with the first pass's buffers: B stays the GPU's
 *   late    the second pass from picture 4 on: A is the GPU's until then
 *   shared  A and B in one buffer, the second pass with a list of its own, the same triangles in another order
 *   copies  the second pass from a copy of A's vertices: nothing says whose depth it wants, so all are the CPU's
 *   alone   a GL_EQUAL draw with no depth of its own in the picture, from the first picture on: the same
 *   back    as copies, but only in the first two pictures: some pictures later the GPU has both sheets again
 *   places  300 small triangles in front, from a buffer of their own, each with a second pass of its own: more places than
 *           the driver notes one by one. A and B stay the GPU's
 * Writes OUT_DIR/fNN.rgba, 320 x 240; run.sh compares them with those of the CPU's vertices. */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
enum { W = 320, H = 240, N = 24, V = (N + 1) * (N + 1), I = N * N * 6 };
static float sheet[2][V][5]; /* x, y, z, s, t */
static unsigned short idx[3][I]; /* the first sheet's, the second's in the same buffer, the first's in another order */
static unsigned char px[W * H * 4];
static GLuint program(const char *v, const char *f)
{
    const char *s[2] = {v, f};
    GLuint p = glCreateProgram();
    for (int k = 0; k < 2; k++) {
        GLuint h = glCreateShader(k ? GL_FRAGMENT_SHADER : GL_VERTEX_SHADER);
        GLint ok;
        glShaderSource(h, 1, &s[k], 0);
        glCompileShader(h);
        glGetShaderiv(h, GL_COMPILE_STATUS, &ok);
        if (!ok)
            exit(1);
        glAttachShader(p, h);
    }
    glBindAttribLocation(p, 0, "p");
    glBindAttribLocation(p, 1, "t");
    glLinkProgram(p);
    return p;
}
static void draw(GLuint p, const float *m, GLuint b, size_t from, GLuint e, int list)
{
    glUseProgram(p);
    glUniformMatrix4fv(glGetUniformLocation(p, "m"), 1, 0, m);
    glBindBuffer(GL_ARRAY_BUFFER, b);
    glVertexAttribPointer(0, 3, GL_FLOAT, 0, 20, (void *)from);
    glVertexAttribPointer(1, 2, GL_FLOAT, 0, 20, (void *)(from + 12));
    glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, e);
    glDrawElements(GL_TRIANGLES, I, GL_UNSIGNED_SHORT, (void *)(size_t)(list * I * 2));
}
int main(int argc, char **argv)
{
    static const EGLint ca[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8,
                                EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_DEPTH_SIZE, 24, EGL_NONE},
                        sa[] = {EGL_WIDTH, W, EGL_HEIGHT, H, EGL_NONE}, xa[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLConfig g;
    EGLint n;
    GLuint b[5], e;
    if (argc < 3 || !eglInitialize(d, 0, 0) || !eglChooseConfig(d, ca, &g, 1, &n) || !n)
        return 1;
    const char *const way = argv[1];
#define CASE(X) (!strcmp(way, X))
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLSurface s = eglCreatePbufferSurface(d, g, sa);
    EGLContext x = eglCreateContext(d, g, EGL_NO_CONTEXT, xa);
    eglMakeCurrent(d, s, s, x);
    const GLuint base = program("attribute vec3 p; attribute vec2 t; uniform mat4 m; varying vec2 u; void main() { gl_Position = m * vec4(p, 1.0); u = t; }",
                                "precision mediump float; varying vec2 u; void main() { gl_FragColor = vec4(0.3 * u, 0.2, 1.0); }"),
                 light = program("attribute vec3 p; attribute vec2 t; uniform mat4 m; varying vec4 k; void main() { gl_Position = m * vec4(p, 1.0); k = vec4(1.0 - t, t.x, 1.0); }",
                                 "precision mediump float; varying vec4 k; void main() { gl_FragColor = 0.6 * k; }");
    for (int k = 0; k < 2; k++)
        for (int y = 0; y <= N; y++)
            for (int i = 0; i <= N; i++) {
                const float a = i * 2.f / N - 1, c = y * 2.f / N - 1,
                            v[5] = {a, c, 0.23f * sinf(5 * a + k) * cosf(4.3f * c) + (k ? 0.4f : 0), i / (float)N, y / (float)N};
                memcpy(sheet[k][y * (N + 1) + i], v, sizeof v);
            }
    for (int y = 0, j = 0; y < N; y++)
        for (int i = 0; i < N; i++) {
            const int q = y * (N + 1) + i, c[6] = {q, q + 1, q + N + 1, q + 1, q + N + 2, q + N + 1};
            for (int k = 0; k < 6; k++, j++) {
                idx[0][j] = c[k];
                idx[1][j] = c[k] + V;
                idx[2][I - 6 - j / 6 * 6 + j % 6] = c[k];
            }
        }
    /* 0: A, 1: B, 2: a copy of A, 3: A and behind it B */
    glGenBuffers(4, b);
    glGenBuffers(1, &e);
    for (int k = 0; k < 4; k++) {
        glBindBuffer(GL_ARRAY_BUFFER, b[k]);
        glBufferData(GL_ARRAY_BUFFER, sizeof sheet[0] * (k == 3 ? 2 : 1), sheet[k == 1], GL_STATIC_DRAW);
    }
    glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, e);
    glBufferData(GL_ELEMENT_ARRAY_BUFFER, sizeof idx, idx, GL_STATIC_DRAW);
    static float small[4 * 300][5]; /* the fourth of each is not used: the places do not touch */
    static unsigned short corner[I];
    for (int k = 0; k < 300; k++)
        for (int j = 0; j < 3; j++) {
            const float v[5] = {(k % 20) / 10.f - 0.95f + 0.07f * (j == 1), (k / 20) / 7.5f - 0.95f + 0.09f * (j == 2), 0.8f, j / 2.f, k / 300.f};
            memcpy(small[4 * k + j], v, sizeof v);
            corner[3 * k + j] = 4 * k + j;
        }
    GLuint few;
    glGenBuffers(1, b + 4);
    glBindBuffer(GL_ARRAY_BUFFER, b[4]);
    glBufferData(GL_ARRAY_BUFFER, sizeof small, small, GL_STATIC_DRAW);
    glGenBuffers(1, &few);
    glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, few);
    glBufferData(GL_ELEMENT_ARRAY_BUFFER, sizeof corner, corner, GL_STATIC_DRAW); /* the rest: triangles without an area */
    glEnableVertexAttribArray(0);
    glEnableVertexAttribArray(1);
    glEnable(GL_DEPTH_TEST);
    glBlendFunc(GL_ONE, GL_ONE);
    glClearColor(0.1f, 0.1f, 0.1f, 1);
    for (int f = 0; f < 12; f++) {
        const float a = 0.37f * f + 0.2f, c = cosf(a), i = sinf(a), z = 1, l = 9, q = 1.7f, away = -3.3f - 0.05f * f,
                    P[4] = {q * H / W, q, (l + z) / (z - l), 2 * l * z / (z - l)},
                    /* the projection times a move by away times a turn round y and a little round x */
                    R[9] = {c, 0.3f * i, -i, 0, 1, 0.3f, i, -0.3f * c, c},
                    M[16] = {P[0] * R[0], P[1] * R[1], P[2] * R[2], -R[2], P[0] * R[3], P[1] * R[4], P[2] * R[5], -R[5],
                             P[0] * R[6], P[1] * R[7], P[2] * R[8], -R[8], 0, 0, P[2] * away + P[3], -away};
        const int one = CASE("shared");
        glDepthFunc(GL_LESS);
        glDepthMask(1);
        glDisable(GL_BLEND);
        glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
        if (!CASE("alone"))
            draw(base, M, one ? b[3] : b[0], 0, e, 0);
        draw(base, M, one ? b[3] : b[1], 0, e, one);
        if (CASE("places")) {
            draw(base, M, b[4], 0, few, 0);
            glDepthFunc(GL_EQUAL);
            glDepthMask(0);
            glEnable(GL_BLEND);
            glUseProgram(light);
            glUniformMatrix4fv(glGetUniformLocation(light, "m"), 1, 0, M);
            for (int k = 0; k < 300; k++)
                glDrawArrays(GL_TRIANGLES, 4 * (k * 7 % 300), 3);
        } else if (!CASE("none") && (f >= 4 || !CASE("late")) && (f < 2 || !CASE("back"))) {
            glDepthFunc(GL_EQUAL);
            glDepthMask(0);
            glEnable(GL_BLEND);
            draw(light, M, one ? b[3] : CASE("copies") || CASE("back") ? b[2] : b[0], 0, e, one ? 2 : 0);
        }
        glReadPixels(0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, px);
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
