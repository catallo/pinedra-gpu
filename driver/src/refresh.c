/* refresh.c - When the screen refreshes, and when each frame was finished and shown, for a program that
 * places its own frames (0.5.89; asked for by a port that wants to read its controllers as late as it can):
 *
 *     int pnd_gl_refresh_info(uint64_t *last_ns, uint32_t *period_ns, uint64_t *count);
 *     int pnd_gl_frame_info(uint32_t frame, pnd_gl_frame_times *out);
 *     int pnd_gl_wait_before_refresh(uint32_t usec);
 *
 * The core counts the refreshes of the screen the vertical sync follows (CTRL + 0x2008, doc/CORE.md §6) and
 * says which framebuffer that screen took at the last one. It has no clock the ARM could read, so the times
 * are made here: a thread, started by the first of these calls (a program that makes none has none), reads
 * the word every 60 us around the moment a refresh is due and so sees the count change between two readings.
 * A straight line through the last 32 changes seen gives the time of every refresh, the next ones too: both
 * clocks are crystals. The first 32 refreshes are watched one after the other, then every eighth. A change is taken when its two readings lie close together (the thread was not held up).
 *
 * The line is dropped and made anew when the count does not follow it any more: another mode, another
 * refresh rate (pnd_gl_set_refresh), "VSync follows" changed in the OSD. The calls return 0 until then.
 *
 * A frame's times need readings between its swap and its end as well: every 500 us while a frame is on its
 * way, from the first pnd_gl_frame_info on.
 */
#ifndef _GNU_SOURCE                     /* (the ES2 driver's build gives it) */
#define _GNU_SOURCE
#endif
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/prctl.h>
#include <time.h>

#include "refresh.h"

#define WATCH_NS 60000                  /* between two readings around a refresh */
#define LEAD_NS 400000                  /* the readings start this long before it is due */
#define TIGHT_NS 250000                 /* two readings at most this far apart make an observation */
#define OFF_NS 300000                   /* the count this far from the line: not this line's */
#define FRAME_NS 500000                 /* between two readings while a frame is on its way */
#define SLICE_NS 200000000              /* the longest sleep */
#define STILL_NS 100000000              /* a count that stands still this long: no screen */
#define OBS 32
#define FIRST 4                         /* observations before the line is told */
#define EVERY 8                         /* refreshes from one watched to the next, with all OBS seen */
#define FRAMES 16

static pthread_mutex_t life = PTHREAD_MUTEX_INITIALIZER;        /* the thread's start and end */
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;          /* what follows */
static pthread_cond_t wake;            /* a frame went out, or the end (its clock: CLOCK_MONOTONIC) */
static int wake_made;
static pnd_dev *dv;
static pthread_t th;
static _Atomic int running, quit, frames_on;
_Atomic int refresh_varies, refresh_not_ours;

/* the line: refresh `at` + n happens at t + n * period, once OK */
static struct {
    int ok;
    uint64_t at;
    int64_t t;
    double period;
} line;

static struct frame {
    uint32_t n, base, fence;
    int sent, final;
    uint64_t swap_ns, done_ns, shown_ns, shown_refresh;
} fr[FRAMES];
static uint32_t n_called, n_sent;       /* the program's swaps called, and handed to the core */
static uint64_t waited_for;             /* the refresh pnd_gl_wait_before_refresh last returned for */
static int64_t waited_at;               /* and when it was called, 0 never */

static int64_t now_ns(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

static void sleep_until(int64_t ns)
{
    struct timespec t = { (time_t)(ns / 1000000000), (long)(ns % 1000000000) };
    while (clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &t, NULL) == 4 /* EINTR */)
        ;
}

static int64_t due(uint64_t refresh)
{
    return line.t + (int64_t)((double)(int64_t)(refresh - line.at) * line.period);
}

/* the last refresh at or before T by the line */
static uint64_t last_at(int64_t t)
{
    double n = (double)(t - line.t) / line.period;
    int64_t k = (int64_t)n;
    if ((double)k > n)
        k--;
    return line.at + (uint64_t)k;
}

/* -------------------------------------------------------------- the thread */

static struct {
    uint64_t n;
    int64_t t;
} obs[OBS];
static unsigned n_obs;                  /* seen since the line was begun */

static void line_drop(void)
{
    n_obs = 0;
    line.ok = 0;
}

/* least squares through the observations, around the newest */
static void line_fit(void)
{
    unsigned m = n_obs < OBS ? n_obs : OBS;
    uint64_t n0 = obs[(n_obs - 1) % OBS].n;
    int64_t t0 = obs[(n_obs - 1) % OBS].t;
    double sx = 0, sy = 0, sxx = 0, sxy = 0;
    for (unsigned i = 0; i < m; i++) {
        double x = (double)(int64_t)(obs[i].n - n0), y = (double)(obs[i].t - t0);
        sx += x, sy += y, sxx += x * x, sxy += x * y;
    }
    double d = m * sxx - sx * sx;
    if (m < 2 || d <= 0)
        return;
    line.period = (m * sxy - sx * sy) / d;
    line.at = n0;
    line.t = t0 + (int64_t)((sy - line.period * sx) / m);
    line.ok = n_obs >= FIRST && line.period > 4e6 && line.period < 60e6;
}

/* the frames: finished ones by the fence, and at a new refresh the one the screen took */
static void look_frames(uint64_t n, uint32_t base, int fresh, int64_t t)
{
    uint32_t fence = dev_fence_read(dv);
    struct frame *s = NULL;
    for (int i = 0; i < FRAMES; i++) {
        struct frame *f = &fr[i];
        if (!f->sent || f->final)
            continue;
        if (!f->done_ns && (int32_t)(fence - f->fence) >= 0)
            f->done_ns = (uint64_t)t;
    }
    if (!fresh)
        return;
    for (int i = 0; i < FRAMES; i++)
        if (fr[i].sent && fr[i].done_ns && fr[i].base == base && (!s || (int32_t)(fr[i].n - s->n) > 0))
            s = &fr[i];
    if (!s || s->final)
        return;
    int64_t at = line.ok ? due(n) : t;
    s->shown_ns = (uint64_t)(at < t ? at : t), s->shown_refresh = n, s->final = 1;
    if (s->done_ns > s->shown_ns)       /* seen up to a reading late, and the screen had it */
        s->done_ns = s->shown_ns;
    for (int i = 0; i < FRAMES; i++)    /* one before it that no refresh took is not shown any more */
        if (fr[i].sent && !fr[i].final && (int32_t)(fr[i].n - s->n) < 0)
            fr[i].final = 1;
}

static int frames_open(void)
{
    for (int i = 0; i < FRAMES; i++)
        if (fr[i].sent && !fr[i].final)
            return 1;
    return 0;
}

/* the thread's sleep, with mu held around it */
static void rest(int64_t until)
{
    struct timespec t = { (time_t)(until / 1000000000), (long)(until % 1000000000) };
    if (!atomic_load(&quit))
        pthread_cond_timedwait(&wake, &mu, &t);
}

static void *watch(void *arg)
{
    (void)arg;
    prctl(PR_SET_NAME, "pnd-refresh");
    prctl(PR_SET_TIMERSLACK, 1UL);      /* else 50 us are added to every sleep */
    uint64_t n = 0, bad_at = 0;
    uint32_t c0 = 0, scr0 = 0;
    int have = 0, bad = 0;
    int64_t before0 = 0, changed = now_ns();
    while (!atomic_load(&quit)) {
        uint32_t c, base, scr;
        int64_t before = now_ns();
        if (dev_core_gone() || !dev_screen(dv, &c, &scr, &base)) {
            pthread_mutex_lock(&mu);
            line_drop();
            have = 0;
            rest(before + SLICE_NS);
            pthread_mutex_unlock(&mu);
            continue;
        }
        int64_t after = now_ns();
        pthread_mutex_lock(&mu);
        uint32_t step = have ? (c - c0) & 0xFFFF : 0;
        if (have && scr != scr0)
            line_drop(), bad = 0;
        n += step;
        if (step)
            changed = after;
        int seen = 0;
        if (n_obs >= FIRST && line.ok) {
            /* the count is C from its refresh on and until the next */
            int64_t late = due(n) - after, early = before - due(n + 1);
            if (late > OFF_NS || early > OFF_NS) {
                if (!bad || bad_at != n)
                    bad++, bad_at = n;
                if (bad >= 3 || early > 50000000)
                    line_drop(), bad = 0;
            } else
                seen = 1;
        }
        if (step == 1 && after - before0 <= TIGHT_NS && (seen || !line.ok)) {
            obs[n_obs % OBS].n = n;
            obs[n_obs % OBS].t = before0 + (after - before0) / 2;
            n_obs++;
            if (n_obs == 2 * OBS)       /* a ring: the count only says how full it is */
                n_obs = OBS;
            line_fit();
            bad = 0;
        }
        if (atomic_load(&frames_on))
            look_frames(n, base, step > 0, after);
        c0 = c, scr0 = scr, have = 1, before0 = before;
        /* the next reading */
        int64_t next;
        if (bad)
            next = after + 1000000;
        else if (!line.ok)
            next = after + (after - changed > STILL_NS ? 5000000 : WATCH_NS);
        else {
            uint64_t k = obs[(n_obs + OBS - 1) % OBS].n + (n_obs < OBS ? 1 : EVERY);
            if ((int64_t)(k - n) < 1)
                k = n + 1;
            int64_t from = due(k) - LEAD_NS;
            next = from > after + WATCH_NS ? from : after + WATCH_NS;
            /* the framebuffer of every refresh, while a frame may be taken at it */
            if (atomic_load(&frames_on) && frames_open() && next > after + FRAME_NS)
                next = after + FRAME_NS;
        }
        rest(next < after + SLICE_NS ? next : after + SLICE_NS);
        pthread_mutex_unlock(&mu);
    }
    return NULL;
}

/* the thread runs, from the first call on; 0 without a context */
static int started(void)
{
    if (atomic_load(&running))
        return 1;
    pthread_mutex_lock(&life);
    if (dv && !atomic_load(&running)) {
        pthread_attr_t at;
        atomic_store(&quit, 0);
        if (!wake_made) {
            pthread_condattr_t ca;
            pthread_condattr_init(&ca);
            pthread_condattr_setclock(&ca, CLOCK_MONOTONIC);
            pthread_cond_init(&wake, &ca);
            pthread_condattr_destroy(&ca);
            wake_made = 1;
        }
        line_drop();
        pthread_attr_init(&at);
        pthread_attr_setstacksize(&at, 64 << 10);
        if (!pthread_create(&th, &at, watch, NULL))
            atomic_store(&running, 1);
        pthread_attr_destroy(&at);
    }
    pthread_mutex_unlock(&life);
    return atomic_load(&running);
}

void refresh_open(pnd_dev *d)
{
    pthread_mutex_lock(&life);
    pthread_mutex_lock(&mu);
    memset(fr, 0, sizeof fr);
    n_called = n_sent = 0;
    waited_for = 0, waited_at = 0;
    dv = d;
    pthread_mutex_unlock(&mu);
    pthread_mutex_unlock(&life);
}

void refresh_close(void)
{
    pthread_mutex_lock(&life);
    if (atomic_load(&running)) {
        pthread_mutex_lock(&mu);
        atomic_store(&quit, 1);
        pthread_cond_signal(&wake);
        pthread_mutex_unlock(&mu);
        pthread_join(th, NULL);
        atomic_store(&running, 0);
    }
    pthread_mutex_lock(&mu);
    line_drop();
    dv = NULL;
    pthread_mutex_unlock(&mu);
    pthread_mutex_unlock(&life);
}

/* ------------------------------------------------------------- the swaps */

void refresh_swap_called(void)
{
    uint32_t n = ++n_called;
    if (!atomic_load(&frames_on))
        return;
    pthread_mutex_lock(&mu);
    struct frame *f = &fr[n % FRAMES];
    memset(f, 0, sizeof *f);
    f->n = n;
    f->swap_ns = (uint64_t)now_ns();
    pthread_mutex_unlock(&mu);
}

void refresh_frame_sent(uint32_t base, uint32_t fence)
{
    if (atomic_load(&refresh_not_ours))
        return;
    uint32_t n = ++n_sent;
    if (!atomic_load(&frames_on))
        return;
    pthread_mutex_lock(&mu);
    struct frame *f = &fr[n % FRAMES];
    if (f->n == n && f->swap_ns) {
        f->base = base, f->fence = fence, f->sent = 1;
        if (atomic_load(&running))
            pthread_cond_signal(&wake);
    }
    pthread_mutex_unlock(&mu);
}

int refresh_paced(void)
{
    if (!atomic_load(&running))
        return 0;
    pthread_mutex_lock(&mu);
    int64_t t = waited_at;
    pthread_mutex_unlock(&mu);
    return t && now_ns() - t < 500000000;
}

/* ------------------------------------------------------------- the calls */

/* the line as it holds now: 0 when none does */
static int known(void)
{
    return line.ok && !atomic_load(&refresh_varies);
}

int pnd_gl_refresh_info(uint64_t *last_ns, uint32_t *period_ns, uint64_t *count)
{
    if (!started())
        return 0;
    pthread_mutex_lock(&mu);
    int ok = known();
    if (ok) {
        uint64_t k = last_at(now_ns());
        if (last_ns)
            *last_ns = (uint64_t)due(k);
        if (period_ns)
            *period_ns = (uint32_t)(line.period + 0.5);
        if (count)
            *count = k;
    }
    pthread_mutex_unlock(&mu);
    return ok;
}

int pnd_gl_frame_info(uint32_t frame, pnd_gl_frame_times *out)
{
    if (!started())
        return 0;
    atomic_store(&frames_on, 1);
    pthread_mutex_lock(&mu);
    struct frame *f = NULL;
    if (frame) {
        f = &fr[frame % FRAMES];
        if (f->n != frame || !f->swap_ns)
            f = NULL;
    } else
        for (int i = 0; i < FRAMES; i++)
            if (fr[i].final && fr[i].shown_ns && (!f || (int32_t)(fr[i].n - f->n) > 0))
                f = &fr[i];
    int r = 0;
    if (f) {
        r = f->final ? 2 : 1;
        if (out) {
            out->frame = f->n;
            out->swap_ns = f->swap_ns, out->done_ns = f->done_ns;
            out->shown_ns = f->shown_ns, out->shown_refresh = f->shown_refresh;
        }
    }
    pthread_mutex_unlock(&mu);
    return r;
}

int pnd_gl_wait_before_refresh(uint32_t usec)
{
    if (!started())
        return 0;
    if (usec > 100000)
        usec = 100000;
    pthread_mutex_lock(&mu);
    if (!known()) {
        pthread_mutex_unlock(&mu);
        return 0;
    }
    int64_t now = now_ns(), before = (int64_t)usec * 1000;
    /* one return a refresh: the one after the last call's. A call that comes too late for its moment returns
     * at once, for the same refresh, so a slow frame does not cost a second one; only when that refresh is
     * over, or its moment by more than a refresh, a later one is taken */
    uint64_t k = last_at(now) + 1, m = last_at(now + before - (int64_t)line.period) + 1;
    if ((int64_t)(m - k) > 0)
        k = m;
    if (waited_for && (int64_t)(waited_for + 1 - k) > 0 && waited_for + 1 - k < 16)
        k = waited_for + 1;
    waited_for = k, waited_at = now;
    int64_t until = due(k) - before;
    pthread_mutex_unlock(&mu);
    if (until > now)
        sleep_until(until);
    return 1;
}
