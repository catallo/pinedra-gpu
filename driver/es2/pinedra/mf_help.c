/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* The second core's part of a large draw's vertices. mf_share() cuts a loop
 * into pieces that the caller and one helper thread take in turn. A helper that
 * comes late finds nothing left, and nobody waits for it: MiSTer's main program
 * lives on that core. So the most a busy core costs is one piece.
 *
 * PND_ES2_HELP=0: no helper. 2: no helper either, but the pieces from the last
 * to the first, which shows what depends on their order (the tests) */
#include <errno.h>
#include <limits.h>
#include <linux/futex.h>
#include <sched.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <unistd.h>
#include "util/os_time.h"
#include "mf_driver.h"

/* NOBODY: a job is there to join; the helper then makes it JOINED and, when it
 * finds no more pieces, IDLE. The caller takes back a job nobody joined */
enum { IDLE, NOBODY, JOINED, QUIT };
enum { AWAKE = 40000 }; /* ns that the helper looks for the next job: a draw has
                           a few, one soon after the other */
struct mf_help {
   thrd_t thread;
   int state, asleep, cpu;
   mf_piece fn;
   void *data;
   unsigned n, step, next;
};

static void
pieces(struct mf_help *h, unsigned who)
{
   unsigned at;
   while ((at = __atomic_fetch_add(&h->next, h->step, __ATOMIC_RELAXED)) < h->n)
      h->fn(h->data, at, MIN2(at + h->step, h->n), who);
}

static int
helper(void *data)
{
   struct mf_help *h = data;
   cpu_set_t one;
   CPU_ZERO(&one);
   CPU_SET(h->cpu, &one);
   const int tid = syscall(SYS_gettid);
   if (sched_setaffinity(0, sizeof one, &one) ||
       setpriority(PRIO_PROCESS, tid,
                   debug_get_num_option("PND_ES2_THREAD_NICE", -10)))
      return 0; /* it would only take the caller's time. Nobody waits for it */
   int64_t since = os_time_get_nano();
   for (;;) {
      int s = __atomic_load_n(&h->state, __ATOMIC_ACQUIRE);
      if (s == QUIT)
         return 0;
      if (s == NOBODY &&
          __atomic_compare_exchange_n(&h->state, &s, JOINED, false,
                                      __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) {
         pieces(h, 1);
#ifdef __arm__
         __asm__ volatile("dsb" ::: "memory"); /* what went to the GPU's memory
                                                  leaves this core's buffer */
#endif
         __atomic_store_n(&h->state, IDLE, __ATOMIC_RELEASE);
         since = os_time_get_nano();
         continue;
      }
      if (os_time_get_nano() - since < AWAKE)
         continue;
      __atomic_store_n(&h->asleep, 1, __ATOMIC_SEQ_CST);
      s = __atomic_load_n(&h->state, __ATOMIC_SEQ_CST);
      if (s == IDLE)
         syscall(SYS_futex, &h->state, FUTEX_WAIT_PRIVATE, IDLE, NULL, NULL, 0);
      __atomic_store_n(&h->asleep, 0, __ATOMIC_SEQ_CST);
      since = os_time_get_nano();
   }
}

static struct mf_help *
start(void)
{
   struct mf_help *h = CALLOC_STRUCT(mf_help);
   if (!h)
      return NULL;
   h->cpu = !sched_getcpu();
   if (thrd_create(&h->thread, helper, h) != thrd_success) {
      FREE(h);
      return NULL;
   }
   return h;
}

void
mf_share(struct mf_context *c, unsigned n, unsigned step, mf_piece fn,
         void *data)
{
   struct mf_screen *s = c->screen;
   if (s->help == 2) {
      for (unsigned at = n ? (n - 1) / step * step : 0; n; at -= step) {
         fn(data, at, MIN2(at + step, n), 0);
         if (!at)
            break;
      }
      return;
   }
   /* the driver's own thread is on the second core already */
   if (n >= 2 * step && s->help && s->hw && !s->threaded && !c->help &&
       !(c->help = start()))
      s->help = 0;
   struct mf_help *h = c->help;
   if (!h || n < 2 * step) {
      if (n)
         fn(data, 0, n, 0);
      return;
   }
   h->fn = fn;
   h->data = data;
   h->n = n;
   h->step = step;
   h->next = 0;
   __atomic_store_n(&h->state, NOBODY, __ATOMIC_SEQ_CST);
   if (__atomic_load_n(&h->asleep, __ATOMIC_SEQ_CST))
      syscall(SYS_futex, &h->state, FUTEX_WAKE_PRIVATE, 1, NULL, NULL, 0);
   pieces(h, 0);
   int was = NOBODY;
   if (!__atomic_compare_exchange_n(&h->state, &was, IDLE, false,
                                    __ATOMIC_ACQUIRE, __ATOMIC_ACQUIRE))
      while (__atomic_load_n(&h->state, __ATOMIC_ACQUIRE) != IDLE)
         ; /* its last piece */
}

void
mf_help_free(struct mf_help *h)
{
   if (!h)
      return;
   __atomic_store_n(&h->state, QUIT, __ATOMIC_SEQ_CST);
   syscall(SYS_futex, &h->state, FUTEX_WAKE_PRIVATE, INT_MAX, NULL, NULL, 0);
   thrd_join(h->thread, NULL);
   FREE(h);
}
