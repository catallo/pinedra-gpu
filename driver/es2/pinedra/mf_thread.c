/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* PND_ES2_THREAD=1: the program's calls are recorded (Mesa's u_threaded_context)
   and our driver runs them in a thread on the second core. MiSTer's main
   program lives there too and reads the controllers: the thread has nice -10,
   with which main keeps about a tenth of the core. With -20 it got 2 %, and
   input came late and in bursts (measured by Pinedra's author,
   doc/findings/2026-12-16-ideas-from-the-gl-driver.md). */
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include "util/os_time.h"
#include "mf_driver.h"

enum {
   AHEAD = 1
}; /* pictures that the program may be ahead of the thread: more would only
      delay what a button does */
struct mf_frames {
   mtx_t lock;
   cnd_t change;
   unsigned asked, shown;
   void (*flush)(struct pipe_context *, struct pipe_fence_handle **, unsigned);
};

static void
start(void *data) /* the thread's first work */
{
   struct mf_screen *s = data;
   __atomic_store_n(&s->thread_tid, (int)syscall(SYS_gettid), __ATOMIC_RELAXED);
   if (!s->hw)
      return; /* on a PC there is no reason to choose */
   const int cpu = debug_get_num_option("PND_ES2_THREAD_CPU", 1),
             nice = debug_get_num_option("PND_ES2_THREAD_NICE", -10);
   cpu_set_t one;
   CPU_ZERO(&one);
   CPU_SET(cpu, &one);
   if (sched_setaffinity(0, sizeof one, &one))
      perror("pinedra: the driver's thread stays where it is");
   if (setpriority(PRIO_PROCESS, syscall(SYS_gettid), nice))
      perror("pinedra: the driver's thread keeps its priority");
#ifdef SYS_sched_setattr
   /* short turns: main gets its tenth in smaller pieces, so a key takes half as
    * long through it (median 5 ms, 90 % below 9; with the usual 1.4 ms turns 9
    * and 18) */
   struct {
      uint32_t size, policy;
      uint64_t flags;
      int32_t nice;
      uint32_t priority;
      uint64_t runtime, deadline, period;
   } a = {.size = 48, .nice = nice, .runtime = 100000};
   syscall(SYS_sched_setattr, 0, &a, 0); /* older kernels ignore the runtime */
#endif
}

/* Nobody waits for a flush without a fence. One with a fence runs at once,
 * since a fence is the number of a submission. */
static void
flush(struct pipe_context *p, struct pipe_fence_handle **f, unsigned flags)
{
   struct mf_frames *q = mf_context(threaded_context(p)->pipe)->frames;
   q->flush(p, f,
            f ? flags & ~(PIPE_FLUSH_DEFERRED | PIPE_FLUSH_ASYNC)
              : flags | PIPE_FLUSH_ASYNC);
}
static struct pipe_fence_handle *
no_fence(struct pipe_context *p, struct tc_unflushed_batch_token *t)
{
   return NULL;
}
static bool
busy(struct pipe_screen *s, struct pipe_resource *r, unsigned usage)
{
   return false;
} /* asked about buffers that no recorded call uses: the GPU never reads them */

struct pipe_context *
mf_thread(struct mf_context *c)
{
   struct mf_screen *s = c->screen;
   if (!s->threaded)
      return &c->base;
   const struct threaded_context_options o = {.create_fence = no_fence,
                                              .is_resource_busy = busy};
   struct threaded_context *tc = NULL;
   struct mf_frames *q = CALLOC_STRUCT(mf_frames);
   if (!q)
      return &c->base;
   setenv("GALLIUM_THREAD", "1",
          0); /* Mesa makes no thread if it sees one CPU, and a program kept on
                 one CPU has only that one */
   mtx_init(&q->lock, mtx_plain);
   cnd_init(&q->change);
   c->frames = q;
   struct pipe_context *p = threaded_context_create(
      &c->base, &s->transfers, mf_replace_storage, &o, &tc);
   if (!tc)
      return p; /* GALLIUM_THREAD=0, or no memory */
   q->flush = p->flush;
   p->flush = flush;
   p->callback(p, start, s, false);
   flush(p, NULL, 0);
   return p;
}

struct later {
   struct mf_context *c;
   struct pipe_resource *r;
   void (*show)(struct mf_screen *, struct mf_context *,
                struct pipe_resource *);
};
static void
run(void *data)
{
   struct later *l = data;
   struct mf_frames *q = l->c->frames;
   l->show(l->c->screen, l->c, l->r);
   mf_irq(l->c->screen);
   pipe_resource_reference(&l->r, NULL);
   mtx_lock(&q->lock);
   q->shown++;
   cnd_signal(&q->change);
   mtx_unlock(&q->lock);
   FREE(l);
}
bool
mf_thread_later(struct pipe_context *p, struct pipe_resource *r,
                void (*show)(struct mf_screen *, struct mf_context *,
                             struct pipe_resource *))
{
   if (!p || p->flush != flush)
      return false;
   struct mf_context *c = mf_context(threaded_context(p)->pipe);
   struct mf_frames *q = c->frames;
   struct later *l = CALLOC_STRUCT(later);
   if (!l)
      return false;
   l->c = c;
   l->show = show;
   pipe_resource_reference(&l->r, r);
   p->callback(p, run, l, false);
   flush(p, NULL, 0);
   mtx_lock(&q->lock);
   q->asked++;
   if (q->asked - q->shown > AHEAD) {
      const uint64_t t = os_time_get_nano();
      while (q->asked - q->shown > AHEAD)
         cnd_wait(&q->change, &q->lock);
      __atomic_fetch_add(&c->screen->waited_ns, os_time_get_nano() - t,
                         __ATOMIC_RELAXED);
   }
   mtx_unlock(&q->lock);
   return true;
}
struct mf_context *
mf_unwrap(struct pipe_context *p)
{
   return mf_context(p->flush == flush ? threaded_context(p)->pipe : p);
}
void
mf_frames_free(struct mf_frames *q)
{
   if (!q)
      return;
   mtx_destroy(&q->lock);
   cnd_destroy(&q->change);
   FREE(q);
}
