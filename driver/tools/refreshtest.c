/* refreshtest.c - refresh.c against a screen made up here: a count that follows this machine's clock at a
 * rate of its own, four framebuffers taken in order, a fence. No core (tests/test_refresh.py runs it). */
#define _GNU_SOURCE
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

#include "../src/refresh.h"

static pthread_mutex_t m = PTHREAD_MUTEX_INITIALIZER;
static double period = 1e9 / 59.973;    /* ns */
static int64_t t0;                      /* refresh c0's time */
static uint32_t c0 = 65500;             /* the count passes 65536 in the test */
static int still, fails;

static int64_t now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

static void nap(int64_t ns)
{
    struct timespec t = { ns / 1000000000, ns % 1000000000 };
    nanosleep(&t, NULL);
}

/* the made up frames: done DRAW_NS after they were sent, taken at the refresh after that */
#define DRAW_NS 7000000
#define MAXF 4096
static struct { uint32_t base, fence; int64_t done; } q[MAXF];
static int nq;

static uint32_t base_at(int64_t t)
{
    uint32_t b = 0;
    for (int i = 0; i < nq; i++)
        if (q[i].done <= t)
            b = q[i].base;
    return b;
}

static int64_t last_refresh(int64_t t, uint32_t *c)
{
    int64_t k = (int64_t)floor((double)(t - t0) / period);
    *c = c0 + (uint32_t)k;
    return t0 + (int64_t)(k * period);
}

int dev_screen(pnd_dev *d, uint32_t *refresh, uint32_t *hdmi, uint32_t *base)
{
    (void)d;
    static uint32_t held;
    pthread_mutex_lock(&m);
    uint32_t c;
    int64_t at = last_refresh(now(), &c);
    if (!still)
        held = c;
    *refresh = held & 0xFFFF, *hdmi = 1, *base = base_at(at);
    pthread_mutex_unlock(&m);
    return 1;
}

uint32_t dev_fence_read(pnd_dev *d)
{
    (void)d;
    uint32_t f = 0;
    pthread_mutex_lock(&m);
    int64_t t = now();
    for (int i = 0; i < nq; i++)
        if (q[i].done <= t)
            f = q[i].fence;
    pthread_mutex_unlock(&m);
    return f;
}

int dev_core_gone(void)
{
    return 0;
}

static void chk(int ok, const char *what)
{
    printf("%s: %s\n", ok ? "ok" : "FAIL", what);
    fails += !ok;
}

/* the calls' answer against the made up screen: the largest error over 200 ms, ns; -1 no answer */
static double error(double *per)
{
    double worst = 0;
    for (int i = 0; i < 100; i++) {
        uint64_t last, n;
        uint32_t p;
        if (!pnd_gl_refresh_info(&last, &p, &n))
            return -1;
        double r = ((double)((int64_t)last - t0)) / period;
        double e = fabs(r - round(r)) * period;
        if (e > worst)
            worst = e;
        *per = p;
        nap(2000000);
    }
    return worst;
}

static int wait_known(int want, int64_t ns)
{
    int64_t end = now() + ns;
    while (pnd_gl_refresh_info(NULL, NULL, NULL) != want && now() < end)
        nap(1000000);
    return pnd_gl_refresh_info(NULL, NULL, NULL) == want;
}

int main(void)
{
    double per = 0, e;
    t0 = now() - 12345678;
    chk(!pnd_gl_refresh_info(NULL, NULL, NULL) && !pnd_gl_wait_before_refresh(1000), "no context: 0, no wait");
    refresh_open((pnd_dev *)&m);
    chk(wait_known(1, 500000000), "known within half a second");
    nap(2000000000);
    e = error(&per);
    printf("59.973 Hz: at most %.1f us off, period %.3f us (%.3f)\n", e / 1e3, per / 1e3, period / 1e3);
    chk(e >= 0 && e < 200e3 && fabs(per - period) < 3000, "the refreshes' times and the period");

    /* frames of a program at every refresh, 4 ms after it, 7 ms to draw: each shown at the next */
    pnd_gl_frame_times f;
    pnd_gl_frame_info(0, NULL);
    uint32_t fence = 0, shown_ok = 0, told = 0;
    int64_t sent[121];
    for (uint32_t i = 1; i <= 120; i++) {
        pnd_gl_wait_before_refresh(12000);
        refresh_swap_called();
        int64_t t = now();
        sent[i] = t;
        pthread_mutex_lock(&m);
        q[nq].base = 0x1000 * (1 + i % 4), q[nq].fence = ++fence, q[nq++].done = t + DRAW_NS;
        pthread_mutex_unlock(&m);
        refresh_frame_sent(0x1000 * (1 + i % 4), fence);
        if (i > 4 && pnd_gl_frame_info(i - 3, &f) == 2) {
            told++;
            uint32_t c;
            int64_t at = last_refresh(sent[i - 3] + DRAW_NS, &c) + (int64_t)period;
            int64_t dd = (int64_t)f.done_ns - (sent[i - 3] + DRAW_NS);
            if (f.frame == i - 3 && llabs((int64_t)f.shown_ns - at) < 400000 && dd > -400000 && dd < 1500000)
                shown_ok++;
        }
    }
    printf("frames: %u of 116 told, %u right\n", told, shown_ok);
    chk(told >= 110 && shown_ok >= 105, "a frame's end and its refresh");
    chk(pnd_gl_frame_info(0, &f) == 2 && f.frame >= 115, "frame 0: the last one shown");
    chk(pnd_gl_frame_info(50, &f) == 0, "a frame of long ago is not known");
    chk((sent[120] - sent[20]) / 100.0 > period * 0.99 && (sent[120] - sent[20]) / 100.0 < period * 1.02,
        "the wait: one return a refresh");
    /* a program late for its moment by 2 ms at every tenth frame keeps its refreshes */
    int64_t a = 0;
    for (int i = 0; i < 100; i++) {
        pnd_gl_wait_before_refresh(5000);
        if (!i)
            a = now();
        nap(i % 10 == 5 ? (int64_t)(period + 2e6) : 9000000);
    }
    double mean = (double)(now() - a) / 100;
    printf("late frames: %.3f ms a frame\n", mean / 1e6);
    chk(mean < period * 1.02, "a late frame costs no refresh");

    /* another rate, then a screen that stands still */
    pthread_mutex_lock(&m);
    uint32_t c;
    int64_t at = last_refresh(now(), &c);
    t0 = at + 3000000, c0 = c, period = 1e9 / 50.02;
    pthread_mutex_unlock(&m);
    chk(wait_known(0, 1000000000), "another rate: not known any more");
    chk(wait_known(1, 1000000000), "and known again");
    nap(1500000000);
    e = error(&per);
    printf("50.02 Hz: at most %.1f us off, period %.3f us (%.3f)\n", e / 1e3, per / 1e3, period / 1e3);
    chk(e >= 0 && e < 200e3 && fabs(per - period) < 3000, "the new rate's times");
    still = 1;
    chk(wait_known(0, 1000000000), "a screen that stands still is not known");
    still = 0;
    chk(wait_known(1, 1500000000), "and known when it goes on");
    refresh_varies = 1;
    chk(!pnd_gl_refresh_info(NULL, NULL, NULL) && !pnd_gl_wait_before_refresh(1000), "a screen that waits for frames: 0");
    refresh_varies = 0;
    refresh_close();
    chk(!pnd_gl_refresh_info(NULL, NULL, NULL), "after the end: 0");
    puts(fails ? "FAIL" : "PASS");
    return fails != 0;
}
