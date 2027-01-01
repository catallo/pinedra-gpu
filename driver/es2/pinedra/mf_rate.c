/* SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught.
 * Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER */
/* The screen's rate as the GL core's driver sets it (taken from driver/src/glue.c
   of driver 0.5.83: hz_send, hz_tick, vrr_tick, game_mode, hdr_start; a later
   change there to which TV takes which rate belongs here too), for the
   same settings of Pinedra Collection, on the ES2 profile's core:
     PND_HZ=N   a fixed frame rate (25 to 100, decimals too): the screen's mode
                at that rate (twice it under 45) through main's video_mode
                command, a FreeSync TV told so (tv.c), and each picture waiting
                for one refresh of it (two under 45), unless PND_VSYNC=0
                (swap_rule.h);
     PND_VRR=1  pictures shown when they are finished: after a second of the
                plain mode and two more for the TV, the core waits for each
                frame (dev_frame_wait), at most as long as PND_VRR_MIN (49)
                allows;
   else the TV's game mode asked for a second and a half after the start, as
   for every program of the GL driver (PND_TV_GAME=0, or Collection's TV game
   mode Off: not). PND_HDR at the start beside it. Looked at after each picture
   (mf_rate_tick), in the driver's thread where it has one. The GL driver's
   start animation and overlay are not the ES2 driver's: no waiting for the one,
   no notices on the other. */
#include "mf_rate.h"
#include <fcntl.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include "dev.h"
#include "refresh.h"
#include "tv.h"

static pnd_dev *dev;

static void
say(const char *line)
{
   fputs(line, stderr);
}

/* HDR at the start (PND_HDR=1 HLG, 2 HLG vivid, 3 HLG said with BT.709) */
static void
hdr_start(void)
{
   static int done;
   const char *e = getenv("PND_HDR");
   if (done || !e || !atoi(e))
      return;
   done = 1;
   const int mode = atoi(e);
   if (mode < 0 || mode > 3 || !tv_hdr(mode))
      say("pinedra: PND_HDR: the TV takes no HLG (its EDID), or the HDMI "
          "transmitter could not be written\n");
   else
      fprintf(stderr, "pinedra: HDR on HDMI: %s\n",
              mode == 1 ? "HLG" : mode == 2 ? "HLG vivid" : "HLG (BT.709)");
}

static void
game_mode(void)
{
   if (tv_game_wanted() && tv_game())
      say("pinedra: the TV is asked for its game mode\n");
   hdr_start();
}

/* ---- PND_HZ ---- */
static int hz_want = -1; /* frames a second, rounded (0: none; -1: not read) */
static double hz_mode;   /* the screen's rate for it */
static int hz_step;      /* 0: off; 1: to be set; 2: set and watched */
static double hz_t;
static uint32_t hz_r;
static int hz_said, hz_settle;

int
mf_rate_hz(void)
{
   if (hz_want < 0) {
      const char *e = getenv("PND_HZ");
      const double v = e ? strtod(e, NULL) : 0.0;
      hz_want = v >= 25.0 && v <= 100.0 ? (int)(v + 0.5) : 0;
      hz_mode = !hz_want ? 0.0 : v < 45.0 ? 2.0 * v : v;
   }
   return hz_want;
}

/* the mode for hz_mode to main (glue.c's hz_send); 0 if main takes nothing */
static int
hz_send(void)
{
   char line[128];
   int n;
   if (hz_mode == 50)
      n = snprintf(line, sizeof line,
                   "video_mode 1920,528,44,148,1080,4,5,36,148500,+hsync,+vsync\n");
   else if (hz_mode <= 65)
      n = snprintf(line, sizeof line,
                   "video_mode 1920,88,44,148,1080,4,5,36,%ld,+hsync,+vsync\n",
                   lround(2475.0 * hz_mode));
   else
      n = snprintf(line, sizeof line,
                   "video_mode 960,4,22,74,1080,4,5,36,%ld,+hsync,+vsync,pr\n",
                   lround(2385.0 * hz_mode / 2.0));
   const int fd = open("/dev/MiSTer_cmd", O_WRONLY | O_NONBLOCK);
   if (fd < 0)
      return 0;
   const int ok = write(fd, line, (size_t)n) == n;
   close(fd);
   return ok;
}

/* glue.c's hz_tick: which TV takes which rate is said there */
static void
hz_tick(double t)
{
   uint32_t r;
   if (hz_step == 1 && t - hz_t >= 1.5e6) {
      const char *fs = getenv("PND_FREESYNC");
      int lo = 0, hi = 0, plain = hz_mode == 50 || hz_mode == 60,
          fsync = !plain && (!fs || atoi(fs)) && tv_range(&lo, &hi) &&
                  hz_mode >= lo && hz_mode <= hi,
          close_ = fabs(hz_mode - 60.0) <= 2.0 || fabs(hz_mode - 50.0) <= 2.0,
          tv = fsync && !close_,
          near = !plain && !tv && (fabs(hz_mode - 60.0) <= 2.0 || (fsync && close_));
      hz_step = 0;
      if (plain || near)
         game_mode();
      if (hz_mode == 60)
         ;
      else if (!plain && !tv && !near)
         fprintf(stderr,
                 "pinedra: PND_HZ: the screen stays as it is: %.4g a second "
                 "needs a TV with FreeSync (this one names %d to %d), or a "
                 "rate within 2 of 60\n",
                 hz_mode, lo, hi);
      else if (!tv_1080p())
         fprintf(stderr,
                 "pinedra: PND_HZ: the screen stays in the player's mode: "
                 "%.4g a second takes a 1080p mode, which this screen's EDID "
                 "does not list (or there is none to read)\n",
                 hz_mode);
      else if (tv && !tv_follow(lo, hi > 100 ? 100 : hi, 1))
         say("pinedra: PND_HZ: the screen stays as it is: the HDMI "
             "transmitter could not be written\n");
      else if (!hz_send())
         say("pinedra: PND_HZ: the screen stays as it is: MiSTer's main "
             "program takes no command\n");
      else if (dev_display(dev, &hz_r)) {
         hz_step = 2, hz_t = t, hz_settle = 1;
         fprintf(stderr, "pinedra: the screen at %.4g a second for %d frames a second%s\n",
                 hz_mode, hz_want,
                 near ? " (near a standard rate: without FreeSync)" : "");
      }
   } else if (hz_step == 2 && t - hz_t >= 2e6 && dev_display(dev, &r)) {
      /* main sets HDMI's clock anew when the game changes its window: the mode
         sent again when the screen is not at the rate asked for */
      const double hz = ((r - hz_r) & 0xFFFF) * 1e6 / (t - hz_t);
      if (hz_settle)
         hz_settle = 0;
      else if ((dev_display_flags(dev) & 1) &&
               (hz < hz_mode * 0.97 || hz > hz_mode * 1.03) && hz_send()) {
         hz_settle = 1;
         if (!hz_said++)
            fprintf(stderr, "pinedra: the screen was at %.1f a second: its mode sent again\n", hz);
      }
      hz_t = t, hz_r = r;
   }
}

/* ---- PND_VRR ---- */
static int vrr; /* the step; 0: not asked for, not possible, or given up */
static double vrr_t;
static uint32_t vrr_r;
static int vrr_low, vrr_top;

static void
vrr_tick(double t)
{
   uint32_t r;
   if (vrr == 1 && t - vrr_t >= 1e6 && dev_display(dev, &r)) {
      r = dev_screen_wait(dev, r, 1);
      t = dev_now_us();
      const double hz = ((r - vrr_r) & 0xFFFF) * 1e6 / (t - vrr_t);
      int lo = 0, hi = 0, top = (int)(hz + 0.5);
      const char *e = getenv("PND_VRR_MIN");
      int low = e ? atoi(e) : 49;
      const char *why = NULL;
      if (!dev_frame_wait_ok(dev))
         why = "this core's output cannot wait for frames, or the vertical "
               "sync follows the analog output";
      else if (!tv_range(&lo, &hi))
         why = "the TV names no FreeSync range (or is off)";
      else {
         if (low <= lo)
            low = lo + 1;
         if (top > hi || top * 10 < low * 12)
            why = "the video mode's rate is not far enough above the TV's lowest";
         else if (!tv_follow(lo, top, 1))
            why = "the HDMI transmitter could not be written";
         hdr_start();
      }
      if (why) {
         fprintf(stderr,
                 "pinedra: PND_VRR: frames stay at the mode's %.1f a second: "
                 "%s (TV %d to %d)\n",
                 hz, why, lo, hi);
         vrr = 0;
      } else
         vrr = 2, vrr_t = t, vrr_low = low, vrr_top = top;
   } else if (vrr == 2 && t - vrr_t >= 2e6) {
      dev_frame_wait(dev, (uint32_t)(1000000 / vrr_low));
      vrr = 3;
      refresh_varies = 1; /* its refreshes have no time of their own now */
      fprintf(stderr,
              "pinedra: frames are shown when they are finished, %d to %d a "
              "second (the TV's FreeSync)\n",
              vrr_low, vrr_top);
   }
}

/* ---- neither: the TV's game mode ---- */
static int own_step;
static double own_t;

void
mf_rate_open(pnd_dev *d)
{
   dev = d;
   hz_step = hz_said = hz_settle = 0;
   if (mf_rate_hz() && dev_display(dev, &hz_r))
      hz_step = 1, hz_t = dev_now_us();
   dev_frame_wait(dev, 0); /* none left by a program that did not close */
   const char *vr = getenv("PND_VRR");
   vrr = 0;
   if (vr && vr[0] == '1' && !hz_step && dev_display(dev, &vrr_r)) {
      vrr_r = dev_screen_wait(dev, vrr_r, 1);
      vrr = 1, vrr_t = dev_now_us();
   }
   own_step = !hz_step && !vrr;
   own_t = dev_now_us();
}

void
mf_rate_tick(void)
{
   if (!dev || !(hz_step | vrr | own_step) || vrr == 3)
      return;
   const double t = dev_now_us();
   if (hz_step)
      hz_tick(t);
   if (vrr == 1 || vrr == 2)
      vrr_tick(t);
   if (own_step && t - own_t >= 1.5e6) {
      own_step = 0;
      game_mode();
   }
}

void
mf_rate_close(void)
{
   if (!dev)
      return;
   if (vrr) /* the mode's own refreshes again */
      dev_frame_wait(dev, 0);
   vrr = hz_step = own_step = 0;
   refresh_varies = 0;
   tv_restore(); /* the TV's packets as they were; the mode is main's */
   dev = NULL;
}
