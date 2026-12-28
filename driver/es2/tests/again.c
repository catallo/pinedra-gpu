// SPDX-License-Identifier: GPL-3.0-only
/* again.c - Passes with GL_EQUAL that take the positions and the triangles of the pass before them (mf_again.c): again CASE OUT_DIR
 * draws 8 pictures of a bumpy sheet, turning, with a pass that writes the depth and two with GL_EQUAL and other programs.
 * What a pass takes comes from more than its own buffers, and each case has one thing that is not as in the first pass:
 *   same      nothing: both take it, from the second picture on
 *   close     nothing, the sheet crosses the near plane and the sides
 *   small     nothing, the sheet is far away: most triangles reach no pixel
 *   away      nothing, all of it is beside the picture
 *   place     the second program has the position as another input: it may be taken
 *   select    a selection on w at the end, and other numbers in the programs' other parts: it may be taken
 *   many      nothing, but the sheet is 24 draws, each with a place of its own in the buffer
 *   matrix    a constant of the position
 *   vertices  the vertices, changed between the passes
 *   indices   the indices, changed between the passes
 *   list      the same triangles from another place in the index buffer
 *   part      only some of the triangles
 *   client    the same triangles from the program's own memory
 *   above     nothing, and over it a sheet of another buffer, 20 of the depth's 2^24 steps nearer: it must have no holes
 *   deep      nothing, but the depths are up to 2^24 steps apart, not at most 2^17 as in the other cases
 *   offset    a polygon offset in all passes
 *   zero      as above, with a polygon offset of 0 and 0 in the passes: that is none, and they may be the GPUs
 *   viewport  the viewport
 *   cull      which side is left out
 *   code      the position is calculated in another way
 *   between   nothing, but the vertices and the constants change from picture to picture
 * Writes OUT_DIR/fNN.rgba, 320 x 240; run.sh compares them with those of PND_ES2_AGAIN=0, every byte.
 * A third argument draws a changing list of quads, 24 bytes a vertex, between the passes (PND_ES2_SPRITES). */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
enum { W = 320, H = 240, N = 24, V = (N + 1) * (N + 1), I = N * N * 6 };
static float sheet[V][8]; /* x, y, z, s, t, normal */
static unsigned short idx[2 * I], other[I];
static unsigned char px[W * H * 4];
static GLuint program(const char *v, const char *f, int place)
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
    glBindAttribLocation(p, place, "p");
    glBindAttribLocation(p, !place, "t");
    glBindAttribLocation(p, 2, "n");
    glLinkProgram(p);
    return p;
}
static void draw(GLuint p, const float *m, int place, size_t from, int count, size_t at)
{
    glUseProgram(p);
    glUniformMatrix4fv(glGetUniformLocation(p, "m"), 1, 0, m);
    glVertexAttribPointer(place, 3, GL_FLOAT, 0, 32, (void *)at);
    glVertexAttribPointer(!place, 2, GL_FLOAT, 0, 32, (void *)(at + 12));
    glVertexAttribPointer(2, 3, GL_FLOAT, 0, 32, (void *)(at + 20));
    glDrawElements(GL_TRIANGLES, count, GL_UNSIGNED_SHORT, (void *)from);
}
#define IN "attribute vec3 p; attribute vec2 t; attribute vec3 n; uniform mat4 m; "
#define RANGE 0.007f /* of the depth, at its far end, as a game's level has it */
#define PLACE "gl_Position = m * vec4(p, 1.0); "
#define SELECT "vec4 q = m * vec4(p, 1.0); gl_Position = q.w != 0.0 ? q : vec4(0.0, 0.0, 0.0, -1.0); "
int main(int argc, char **argv)
{
    static const EGLint ca[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8,
                                EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_DEPTH_SIZE, 24, EGL_NONE},
                        sa[] = {EGL_WIDTH, W, EGL_HEIGHT, H, EGL_NONE}, xa[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLConfig g;
    EGLint n;
    GLuint b, b2, e;
    if (argc < 3 || !eglInitialize(d, 0, 0) || !eglChooseConfig(d, ca, &g, 1, &n) || !n)
        return 1;
    const char *const way = argv[1];
#define CASE(X) (!strcmp(way, X))
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLSurface s = eglCreatePbufferSurface(d, g, sa);
    EGLContext x = eglCreateContext(d, g, EGL_NO_CONTEXT, xa);
    eglMakeCurrent(d, s, s, x);
    const int place = CASE("place");
    const int sel = CASE("select");
    const GLuint base = program(sel ? IN "varying vec2 u; void main() { " SELECT "u = fract(t * 0.125 + 0.015625); }" : IN "varying vec2 u; void main() { " PLACE "u = t; }",
                                "precision mediump float; varying vec2 u; void main() { gl_FragColor = vec4(0.3 * u, 0.2, 1.0); }", 0),
                 /* many instructions that are not the position's, and few */
                 light = program(CASE("code") ? IN "varying vec4 k; void main() { gl_Position = m[0] * p.x + (m[1] * p.y + (m[2] * p.z + m[3])); vec3 a = normalize(n + 0.2 * p); k = vec4(max(dot(a, vec3(0.5, 0.6, 0.62)), 0.0) * abs(a), 1.0); }"
                                 : sel ? IN "varying vec4 k; void main() { " SELECT "k = vec4(t * 0.7 + 0.2, n.z * 0.3, 1.0); }"
                                              : IN "varying vec4 k; void main() { vec3 a = normalize(n + 0.2 * p); k = vec4(max(dot(a, vec3(0.5, 0.6, 0.62)), 0.0) * abs(a), 1.0); " PLACE "}",
                                 "precision mediump float; varying vec4 k; void main() { gl_FragColor = 0.6 * k; }", place),
                 glow = program(sel ? IN "varying vec4 k; void main() { " SELECT "k = vec4(1.0 - t, t.x, 1.0); }" : IN "varying vec4 k; void main() { " PLACE "k = vec4(1.0 - t, t.x, 1.0); }",
                                "precision mediump float; varying vec4 k; void main() { gl_FragColor = 0.3 * k; }", 0);
    for (int y = 0; y <= N; y++)
        for (int i = 0; i <= N; i++) {
            const float a = i * 2.f / N - 1, c = y * 2.f / N - 1,
                        v[8] = {a, c, 0.23f * sinf(5 * a) * cosf(4.3f * c), i / (float)N, y / (float)N, -cosf(5 * a), sinf(4.3f * c), 1};
            memcpy(sheet[y * (N + 1) + i], v, sizeof v);
        }
    for (int y = 0, j = 0; y < N; y++)
        for (int i = 0; i < N; i++) {
            const int q = y * (N + 1) + i, c[6] = {q, q + 1, q + N + 1, q + 1, q + N + 2, q + N + 1};
            for (int k = 0; k < 6; k++, j++) {
                idx[j] = idx[I + j] = c[k];
                other[I - 6 - j / 6 * 6 + j % 6] = c[k];
            }
        }
    glGenBuffers(1, &b);
    glGenBuffers(1, &e);
    glGenBuffers(1, &b2);
    glBindBuffer(GL_ARRAY_BUFFER, b2);
    glBufferData(GL_ARRAY_BUFFER, sizeof sheet, sheet, GL_STATIC_DRAW);
    glBindBuffer(GL_ARRAY_BUFFER, b);
    glBufferData(GL_ARRAY_BUFFER, sizeof sheet, sheet, GL_STATIC_DRAW);
    glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, e);
    for (int k = 0; k < 3; k++)
        glEnableVertexAttribArray(k);
    glEnable(GL_DEPTH_TEST);
    glEnable(GL_CULL_FACE);
    if (!CASE("deep"))
        glDepthRangef(1 - RANGE, 1);
    if (CASE("zero")) {
        glEnable(GL_POLYGON_OFFSET_FILL);
        glPolygonOffset(0, 0);
    }
    if (CASE("offset")) {
        glEnable(GL_POLYGON_OFFSET_FILL);
        glPolygonOffset(0.7f, 3);
    }
    glBlendFunc(GL_ONE, GL_ONE);
    glClearColor(0.1f, 0.1f, 0.1f, 1);
    for (int f = 0; f < 8; f++) {
        const float a = 0.37f * f + 0.2f, c = cosf(a), i = sinf(a), z = 1, l = 90, q = 1.7f,
                    away = CASE("close") ? -1.3f : CASE("small") ? -60 : -3.3f - 0.05f * f, side = CASE("away") ? 40 : 0,
                    P[4] = {q * H / W, q, (l + z) / (z - l), 2 * l * z / (z - l)},
                    R[9] = {c, 0.3f * i, -i, 0, 1, 0.3f, i, -0.3f * c, c},
                    M[16] = {P[0] * R[0], P[1] * R[1], P[2] * R[2], -R[2], P[0] * R[3], P[1] * R[4], P[2] * R[5], -R[5],
                             P[0] * R[6], P[1] * R[7], P[2] * R[8], -R[8], P[0] * side, 0, P[2] * away + P[3], -away};
        float M2[16];
        memcpy(M2, M, sizeof M);
        if (CASE("matrix"))
            M2[12] += 0.05f;
        if (CASE("between") || CASE("vertices")) {
            for (int k = 0; k < V; k++)
                sheet[k][2] = 0.23f * sinf(5 * sheet[k][0] + f) * cosf(4.3f * sheet[k][1]);
            glBufferSubData(GL_ARRAY_BUFFER, 0, sizeof sheet, sheet);
        }
        /* as a program that finds its list for each picture */
        glBufferData(GL_ELEMENT_ARRAY_BUFFER, sizeof idx, idx, GL_STREAM_DRAW);
        glViewport(0, 0, W, H);
        glCullFace(GL_BACK);
        glDepthFunc(GL_LESS);
        glDepthMask(1);
        glDisable(GL_BLEND);
        glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
        const int rows = CASE("many") ? N : 1;
        for (int r = 0; r < rows; r++)
            draw(base, M, 0, 0, I / rows, r * (N + 1) * sizeof *sheet);
        if (argc > 3) { /* "sprites": a list of changing quads, 24 bytes a vertex, between the passes (PND_ES2_SPRITES) */
            static struct {
                float x, y, z;
                unsigned char c[4];
                float u, v;
            } q[24];
            static GLuint sp, sb;
            if (!sp) {
                sp = program("attribute vec3 p; attribute vec2 t; attribute vec4 n; varying vec2 u; varying vec4 k;"
                             "void main() { gl_Position = vec4(p, 1.0); u = t; k = n; }",
                             "precision mediump float; varying vec2 u; varying vec4 k;"
                             "void main() { gl_FragColor = vec4(u, 0.5, 1.0) * k; }", 0);
                glGenBuffers(1, &sb);
            }
            for (int j = 0; j < 24; j++) {
                static const int g[6] = {0, 1, 2, 2, 3, 0};
                const int w = g[j % 6], r = w == 1 || w == 2, t = w > 1;
                q[j].x = -0.95f + 0.1f * (j / 6) + 0.08f * r + 0.01f * f;
                q[j].y = 0.8f + 0.1f * t;
                q[j].z = 0;
                memset(q[j].c, 255, 4);
                q[j].u = r;
                q[j].v = t;
            }
            glDisable(GL_DEPTH_TEST);
            glDisable(GL_CULL_FACE);
            glUseProgram(sp);
            glBindBuffer(GL_ARRAY_BUFFER, sb);
            glBufferData(GL_ARRAY_BUFFER, sizeof q, q, GL_STREAM_DRAW);
            glVertexAttribPointer(0, 3, GL_FLOAT, 0, 24, 0);
            glVertexAttribPointer(1, 2, GL_FLOAT, 0, 24, (void *)16);
            glVertexAttribPointer(2, 4, GL_UNSIGNED_BYTE, 1, 24, (void *)12);
            glDrawArrays(GL_TRIANGLES, 0, 24);
            glEnable(GL_DEPTH_TEST);
            glEnable(GL_CULL_FACE);
            glBindBuffer(GL_ARRAY_BUFFER, b);
        }
        glDepthFunc(GL_EQUAL);
        glDepthMask(0);
        glEnable(GL_BLEND);
        if (CASE("vertices")) {
            for (int k = 0; k < V; k += 2)
                sheet[k][2] += 0.1f;
            glBufferSubData(GL_ARRAY_BUFFER, 0, sizeof sheet, sheet);
        }
        if (CASE("indices"))
            glBufferSubData(GL_ELEMENT_ARRAY_BUFFER, I, I, other);
        if (CASE("viewport"))
            glViewport(3, 5, W - 20, H - 20);
        if (CASE("cull"))
            glCullFace(GL_FRONT);
        if (CASE("client"))
            glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, 0);
        for (int k = 0; k < 2; k++)
            for (int r = 0; r < rows; r++)
                draw(k ? glow : light, M2, k ? 0 : place, CASE("client") ? (size_t)idx : CASE("list") ? 2 * I : 0, CASE("part") ? I / 2 : I / rows, r * (N + 1) * sizeof *sheet);
        glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, e);
        if (CASE("above") || CASE("zero")) {
            for (int k = 0; k < 4; k++)
                M2[4 * k + 2] -= 40 / (16777216.f * RANGE) * M2[4 * k + 3];
            glDepthFunc(GL_LEQUAL);
            glBindBuffer(GL_ARRAY_BUFFER, b2);
            draw(glow, M2, 0, 0, I, 0);
            glBindBuffer(GL_ARRAY_BUFFER, b);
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
