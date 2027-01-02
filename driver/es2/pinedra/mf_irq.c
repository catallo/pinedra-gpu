/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2027 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* The USB controller's interrupt, about 8,000 a second while a keyboard or a
   pad is polled. Linux gives them all to CPU 0, the program's, where they take
   about a tenth of its time. With the driver's thread on CPU 1 they go there
   while the program has no time to spare, and back when it has: the rule of the
   OpenGL driver (place_irq() in driver/src/thread.c, doc/DRIVER_THREAD.md).
   PND_USB_IRQ=0 leaves the interrupt alone, 1 keeps it on CPU 1. */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "util/os_time.h"
#include "mf_driver.h"

enum {
   PERIOD = 500 /* ms between two looks at the load */
};
enum { FIXED, BY_LOAD, OFF };
static struct {
   pthread_mutex_t lock; /* the program's end may come while the thread runs */
   bool found;
   int mode, cpu, votes; /* votes: looks in a row that asked for the other CPU */
   char path[48];
   int64_t at, own;      /* the last look: when, and the thread's CPU time, ns */
   unsigned long long idle;
} irq = {.lock = PTHREAD_MUTEX_INITIALIZER, .mode = OFF};

/* the CPUs that may take it, as a mask; 0: not known */
static unsigned
mask(void)
{
   unsigned m = 0;
   FILE *f = fopen(irq.path, "r");
   if (!f)
      return 0;
   if (fscanf(f, "%x", &m) != 1)
      m = 0;
   fclose(f);
   return m;
}
/* 3, both CPUs, is Linux's own setting: the first one then takes it */
static bool
put(int cpu)
{
   FILE *f = fopen(irq.path, "w");
   if (!f)
      return false;
   const bool ok = fputs(cpu ? "2" : "3", f) >= 0;
   if (fclose(f) || !ok)
      return false;
   irq.cpu = cpu;
   return true;
}
static void
find(void)
{
   const int want = debug_get_num_option("PND_USB_IRQ", -1);
   char line[512];
   int n = 0;
   irq.found = true;
   if (!want || debug_get_num_option("PND_ES2_THREAD_CPU", 1) != 1)
      return;
   FILE *f = fopen("/proc/interrupts", "r");
   while (f && !n && fgets(line, sizeof line, f))
      if (strstr(line, "dwc2_hsotg"))
         n = atoi(line);
   if (f)
      fclose(f);
   if (n <= 0)
      return;
   snprintf(irq.path, sizeof irq.path, "/proc/irq/%d/smp_affinity", n);
   /* a program that a signal ended has left it on CPU 1 */
   irq.cpu = mask() == 2;
   irq.mode = want == 1 ? FIXED : BY_LOAD;
}
/* CPU 0's idle time since it started, in clock ticks */
static bool
idle(unsigned long long *t)
{
   unsigned long long i, w;
   FILE *f = fopen("/proc/stat", "r");
   if (!f)
      return false;
   const bool ok = fscanf(f, "cpu %*[^\n] cpu0 %*u %*u %*u %llu %llu", &i, &w) == 2;
   fclose(f);
   if (ok)
      *t = i + w;
   return ok;
}

/* in the driver's thread, after each picture */
void
mf_irq(const struct mf_screen *s)
{
   const int64_t now = os_time_get_nano();
   if (!s->hw || now - irq.at < PERIOD * 1000000ll)
      return;
   pthread_mutex_lock(&irq.lock);
   if (!irq.found)
      find();
   struct timespec c;
   unsigned long long ticks;
   if (irq.mode == OFF || clock_gettime(CLOCK_THREAD_CPUTIME_ID, &c) || !idle(&ticks)) {
      irq.at = now;
      goto out;
   }
   const int64_t own = c.tv_sec * 1000000000ll + c.tv_nsec;
   const double ns = now - irq.at, free0 = (ticks - irq.idle) * 1e9 / sysconf(_SC_CLK_TCK) / ns,
                busy1 = (own - irq.own) / ns;
   const bool first = !irq.at;
   irq.at = now, irq.own = own, irq.idle = ticks;
   if (first && irq.mode == BY_LOAD)
      goto out; /* nothing to compare with yet */
   /* back at a fifth, which is more than the limit for going there and the
      interrupt's own share together: a move does not undo itself */
   const int want = irq.mode == FIXED ? 1
                    : !irq.cpu        ? free0 < 0.05
                                      : !(free0 > 0.2 || (free0 > 0.1 && busy1 > 0.85));
   if (want == irq.cpu) {
      irq.votes = 0;
      goto out;
   }
   if (irq.mode == BY_LOAD && ++irq.votes < 2)
      goto out;
   irq.votes = 0;
   /* a start script may place it too: then it is the script's from here on */
   if ((mask() == 2) != irq.cpu || !put(want)) {
      irq.mode = OFF;
      goto out;
   }
   if (s->stats)
      fprintf(stderr,
              "pinedra: the USB interrupt to CPU %d (CPU 0 idle %.0f %%, the "
              "driver's thread %.0f %% of CPU 1)\n",
              want, 100 * free0, 100 * busy1);
out:
   pthread_mutex_unlock(&irq.lock);
}
/* the program ends, or closes the library: as Linux has it */
__attribute__((destructor)) static void
home(void)
{
   pthread_mutex_lock(&irq.lock);
   if (irq.mode != OFF && irq.cpu && mask() == 2)
      put(0);
   irq.mode = OFF;
   pthread_mutex_unlock(&irq.lock);
}
