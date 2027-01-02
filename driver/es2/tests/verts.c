// SPDX-License-Identifier: GPL-3.0-only
/* Draws from buffer objects that stay the same, seen by a moving camera: verts OUT_DIR. The boxes of 256 triangles that
 * vertex programs on the GPU go by (PND_ES2_VERTS, mf_verts.c) are inside, outside and across the clip planes; a buffer
 * changes now and then; indexed and not, lists, strips and fans; blended, whose order shows; the rows of the floor as one
 * strip, joined by triangles with a corner twice, and a draw of nothing but such triangles. Writes OUT_DIR/NAME.rgba,
 * 320 x 240, for compare.py: the pictures with the GPU's vertices are those with the CPU's but for a few pixels.
 * verts OUT_DIR w: the vertex programs end as OpenCE's do, with another position where w is 0. In every 12th picture the
 * camera stands so that the w of a row of vertices is exactly 0.
 * verts OUT_DIR thin: every 37th triangle of the indexed lists has a corner twice. The GPU gets a draw without them, and
 * the boxes that the CPU draws must still be the right part of the list. */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
enum { W = 320, H = 240, N = 64, GREATEST = N / 4 }; /* a floor of N x N squares; the greatest of v.t */
struct v {
    float p[3], t[2];
    unsigned char c[4], n[4], q[4], r[4]; /* 21 components: more than four input registers */
};
static struct v at(int x, int y, float h)
{
    const float a = x * 20.f / N - 10, b = y * 20.f / N - 10;
    struct v v = {{a, h * sinf(a * 1.3f) * cosf(b * 0.9f) - 1, b}, {x / 4.f, y / 4.f}, {x * 4, y * 4, 255 - x * 2, 160},
                  {y * 3, 255 - y * 3, x * 3, 255}, {200, x * 2 + 100, 255 - y, 255}, {x * 3 + y, 128, y * 2, 160}};
    return v;
}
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
static GLuint vertex(const char *a, const char *b, const char *c)
{
    char s[1024];
    snprintf(s, sizeof s, "%s%s%s", a, b, c);
    return shader(GL_VERTEX_SHADER, s);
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
static struct v list[N * N * 6], grid[(N + 1) * (N + 1)], strip[2 * N + 2], fan[130];
static unsigned short idx[N * N * 6], join[N * (2 * N + 4)], none[96];
static unsigned char px[W * H * 4];
static int thin;
static void arrays(GLuint b)
{
    glBindBuffer(GL_ARRAY_BUFFER, b);
    glVertexAttribPointer(0, 3, GL_FLOAT, 0, sizeof(struct v), (void *)0);
    glVertexAttribPointer(1, 2, GL_FLOAT, 0, sizeof(struct v), (void *)12);
    glVertexAttribPointer(2, 4, GL_UNSIGNED_BYTE, 1, sizeof(struct v), (void *)20);
    for (int k = 0; k < 3; k++)
        glVertexAttribPointer(3 + k, 4, GL_UNSIGNED_BYTE, 1, sizeof(struct v), (void *)(size_t)(24 + 4 * k));
}
static void fill(float h)
{
    int n = 0;
    for (int y = 0; y <= N; y++)
        for (int x = 0; x <= N; x++)
            grid[y * (N + 1) + x] = at(x, y, h);
    for (int y = 0; y < N; y++)
        for (int x = 0; x < N; x++) {
            const int q = y * (N + 1) + x, c[6] = {q, q + 1, q + N + 1, q + 1, q + N + 2, q + N + 1};
            for (int k = 0; k < 6; k++) {
                idx[n] = c[k];
                list[n++] = grid[c[k]];
            }
        }
    for (int k = 0; thin && k < N * N * 2; k += 37)
        idx[3 * k + 1] = idx[3 * k];
    n = 0;
    for (int y = 0; y < N; y++) {
        join[n++] = y * (N + 1);
        for (int x = 0; x <= N; x++)
            join[n++] = y * (N + 1) + x, join[n++] = (y + 1) * (N + 1) + x;
        join[n++] = (y + 1) * (N + 1) + N;
    }
    for (int k = 0; k < 96; k++)
        none[k] = k / 3 * 40 + (k % 3 == k / 3 % 3 ? 900 : 0);
    for (int x = 0; x <= N; x++) {
        strip[2 * x] = at(x, 10, h);
        strip[2 * x + 1] = at(x, 14, h);
        strip[2 * x].p[1] += 1;
    }
    fan[0] = at(N / 2, N / 2, h);
    fan[0].p[1] = 2;
    for (int k = 0; k < 129; k++) {
        fan[k + 1] = at((k * 5) % N, 7, h);
        fan[k + 1].p[0] = 3 * cosf(k * 6.2831853f / 128);
        fan[k + 1].p[2] = 3 * sinf(k * 6.2831853f / 128);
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
    GLuint b[7];
    if (argc < 2 || !eglInitialize(d, 0, 0) || !eglChooseConfig(d, ca, &g, 1, &n) || !n)
        return 1;
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLSurface s = eglCreatePbufferSurface(d, g, sa);
    EGLContext x = eglCreateContext(d, g, EGL_NO_CONTEXT, xa);
    eglMakeCurrent(d, s, s, x);
    const int guard = argc > 2 && *argv[2] == 'w';
    thin = argc > 2 && *argv[2] == 't';
    const char *end = guard ? "uniform vec4 clip_scale, clip_offset; void main() { vec4 at = m * vec4(p, 1.0); gl_Position = at.w != 0.0 ? "
                              "vec4(at.xyz * clip_scale.xyz + at.w * clip_offset.xyz, at.w) : vec4(0.0, 0.0, 0.0, -1.0);"
                            : "void main() { gl_Position = m * vec4(p, 1.0);";
    GLuint p = glCreateProgram();
    glAttachShader(p, vertex("attribute vec3 p; attribute vec2 t; attribute vec4 c, n, q, r; uniform mat4 m; varying vec2 u; "
                                               "uniform vec4 e, j; varying vec4 k;", end,
                                               /* constants as they are, in another order, of two
                                                  uniforms, times a value */
                                               " u = t; k = c * 0.6 + n * q * 0.2 + r * 0.2 + "
                                               "n * (e * 0.5) + c * e.wzyx + "
                                               "r * vec4(e.x, j.y, e.z, j.w) - q * j + r * vec4(j.xyz, 0.1); }"));
    glAttachShader(p, shader(GL_FRAGMENT_SHADER, "precision mediump float; varying vec2 u; varying vec4 k; void main() { "
                                                 "gl_FragColor = vec4(k.rgb * (0.6 + 0.4 * step(0.5, fract(u.x)) * step(0.5, fract(u.y))), k.a); }"));
    glBindAttribLocation(p, 0, "p");
    glBindAttribLocation(p, 1, "t");
    glBindAttribLocation(p, 2, "c");
    glBindAttribLocation(p, 3, "n");
    glBindAttribLocation(p, 4, "q");
    glBindAttribLocation(p, 5, "r");
    glLinkProgram(p);
    glUseProgram(p);
    const GLint m = glGetUniformLocation(p, "m");
    glUniform4f(glGetUniformLocation(p, "e"), 0.05f, 0.15f, 0.25f, 0.1f);
    glUniform4f(glGetUniformLocation(p, "j"), 0.2f, 0.02f, 0.12f, 0.07f);
    /* a texture of 24 x 20 that repeats, its coordinates through a matrix and divided by the last: the driver leaves out the
       division and the repeating where the draw needs neither (mf_still_reach()) */
    GLuint pt = glCreateProgram(), tx;
    glAttachShader(pt, vertex("attribute vec3 p; attribute vec2 t; attribute vec4 c; uniform mat4 m, w; varying vec4 u, k; "
                                                "", end, " u = w * vec4(t, 0.0, 1.0); k = c; }"));
    glAttachShader(pt, shader(GL_FRAGMENT_SHADER, "precision mediump float; varying vec4 u, k; uniform sampler2D s; void main() { "
                                                  "gl_FragColor = texture2DProj(s, u) * k; }"));
    glBindAttribLocation(pt, 0, "p");
    glBindAttribLocation(pt, 1, "t");
    glBindAttribLocation(pt, 2, "c");
    glLinkProgram(pt);
    const GLint pm = glGetUniformLocation(pt, "m"), pw = glGetUniformLocation(pt, "w");
    static uint8_t texel[20][24][4];
    for (int y = 0; y < 20; y++)
        for (int k = 0; k < 24; k++)
            for (int j = 0; j < 4; j++)
                texel[y][k][j] = j == 3 ? 255 : 128 + 100 * sinf(6.2831853f * ((j + 1) * k / 24.f + (j == 1 ? 2 : 1) * y / 20.f));
    glGenTextures(1, &tx);
    glBindTexture(GL_TEXTURE_2D, tx);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 24, 20, 0, GL_RGBA, GL_UNSIGNED_BYTE, texel);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glGenBuffers(7, b);
    for (int k = 0; k < 6; k++)
        glEnableVertexAttribArray(k);
    glViewport(0, 0, W, H);
    for (int f = 0; f < 72; f++) {
        const int way = f < 60 ? f % 6 : 6 + (f % 4 == 3); /* list, elements, elements with 100 left out in front, strip, fan, blended list; joined strip, nothing */
        if (f % 12 == 0) {     /* other contents, once in new storage and once in the old */
            fill(0.3f + f / 40.f);
            const void *from[7] = {list, grid, strip, fan, idx, join, none};
            const size_t size[7] = {sizeof list, sizeof grid, sizeof strip, sizeof fan, sizeof idx, sizeof join, sizeof none};
            for (int k = 0; k < 7; k++) {
                const GLenum t = k >= 4 ? GL_ELEMENT_ARRAY_BUFFER : GL_ARRAY_BUFFER;
                glBindBuffer(t, b[k]);
                if (f == 12)
                    glBufferSubData(t, 0, size[k], from[k]);
                else
                    glBufferData(t, size[k], from[k], GL_STATIC_DRAW);
            }
        }
        const int zero = guard && f % 12 == 7; /* looking along an axis from a row of the floor */
        const float a = zero ? 0 : f * 0.7f, c = cosf(a), i = sinf(a), z = 0.1f, l = 60, q = 1.5f,
                    P[16] = {q * H / W, 0, 0, 0, 0, q, 0, 0, 0, 0, (l + z) / (z - l), -1, 0, 0, 2 * l * z / (z - l), 0},
                    R[16] = {c, 0, i, 0, 0, 1, 0, 0, -i, 0, c, 0, 0, 0, 0, 1},
                    T[16] = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 4 * sinf(f * 1.1f), -0.4f * (f % 4), zero ? 5 : 6 * cosf(f * 0.8f), 1};
        float V[16], M[16];
        mul(V, R, T);
        mul(M, P, V);
        glUseProgram(f < 36 ? p : pt);
        glUniformMatrix4fv(f < 36 ? m : pm, 1, 0, M);
        if (guard) {
            glUniform4f(glGetUniformLocation(f < 36 ? p : pt, "clip_scale"), 0.9f, -0.95f, 1, 0);
            glUniform4f(glGetUniformLocation(f < 36 ? p : pt, "clip_offset"), 0.05f, -0.03f, 0, 0);
        }
        /* the coordinates' greatest, t's * g: within the texture; beyond it; q is 2; q changes; both */
        const float g = (const float[]){0.9f, 3, 1.8f, 1, 4}[f % 5] / GREATEST, h = f % 5 > 2 ? 0.8f / GREATEST : 0,
                    w[16] = {g, 0, 0, h, 0, g, 0, 0, 0, 0, 1, 0, 0.05f, 0.05f, 0, f % 5 == 2 ? 2 : 1};
        if (f >= 36)
            glUniformMatrix4fv(pw, 1, 0, w);
        glClearColor(0.1f, 0.2f, 0.3f, 1);
        glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
        way == 5 ? glDisable(GL_DEPTH_TEST) : glEnable(GL_DEPTH_TEST);
        way == 5 ? glEnable(GL_BLEND) : glDisable(GL_BLEND);
        glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
        f % 5 == 4 ? glEnable(GL_CULL_FACE) : glDisable(GL_CULL_FACE);
        arrays(way == 0 || way == 5 ? b[0] : way < 3 || way > 5 ? b[1] : b[way - 1]);
        glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, b[way > 5 ? way - 1 : 4]);
        if (way == 1 || way == 2)
            glDrawElements(GL_TRIANGLES, N * N * 6 - 300 * (way - 1), GL_UNSIGNED_SHORT, (void *)(size_t)(600 * (way - 1)));
        else if (way > 5)
            glDrawElements(way == 6 ? GL_TRIANGLE_STRIP : GL_TRIANGLES, way == 6 ? N * (2 * N + 4) : 96, GL_UNSIGNED_SHORT, (void *)0);
        else
            glDrawArrays(way == 3 ? GL_TRIANGLE_STRIP : way == 4 ? GL_TRIANGLE_FAN : GL_TRIANGLES, 0,
                         way == 3 ? 2 * N + 2 : way == 4 ? 130 : N * N * 6);
        glReadPixels(0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, px);
        char name[512];
        snprintf(name, sizeof name, "%s/f%02d_%s.rgba", argv[1], f, (const char *[]){"list", "elements", "part", "strip", "fan", "blend", "joined", "none"}[way]);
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
