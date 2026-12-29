/* SPDX-License-Identifier: GPL-3.0-only */
/* osd.c - pnd_es2_osd_value and pnd_es2_osd_pressed as a game takes them: by name, once EGL has loaded the driver.
 * On the C model there is no core, so an option has the choice of the game's start and no action was chosen; what they
 * read from a core is the GL driver's code, which driver/tools/osdtest.c checks. run.sh sets the lines. */
#define _GNU_SOURCE
#include <EGL/egl.h>
#include <dlfcn.h>
#include <stdio.h>

int
main(void)
{
   EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
   if (!eglInitialize(d, NULL, NULL)) {
      printf("no EGL\n");
      return 1;
   }
   int (*value)(const char *) = (int (*)(const char *))dlsym(RTLD_DEFAULT, "pnd_es2_osd_value");
   int (*pressed)(const char *) = (int (*)(const char *))dlsym(RTLD_DEFAULT, "pnd_es2_osd_pressed");
   if (!value || !pressed) {
      printf("a call is not there\n");
      return 1;
   }
   if (dlsym(RTLD_DEFAULT, "pnd_gl_osd_value") || dlsym(RTLD_DEFAULT, "pnd_osd_word")) {
      printf("the GL driver's names are visible\n");
      return 1;
   }
   const int ok = value("detail") == 2 && value("DETAIL") == 2 && value("coin") == -1 && value("other") == -1 &&
                  pressed("coin") == 0 && pressed("detail") == -1 && pressed("other") == -1;
   printf("detail %d, coin %d: %s\n", value("detail"), pressed("coin"), ok ? "right" : "WRONG");
   eglTerminate(d);
   return !ok;
}
