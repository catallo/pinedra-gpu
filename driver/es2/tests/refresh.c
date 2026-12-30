/* SPDX-License-Identifier: GPL-3.0-only */
/* refresh.c - pnd_es2_refresh_info, pnd_es2_frame_info and pnd_es2_wait_before_refresh as a game takes them: by name,
 * once EGL has loaded the driver. The C model has no screen, so all three give 0 and the wait does not wait; what they
 * read from a core is the GL driver's code, which driver/tools/refreshtest.c checks against a made up screen. */
#define _GNU_SOURCE
#include <EGL/egl.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>

int
main(void)
{
   EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
   if (!eglInitialize(d, NULL, NULL)) {
      printf("no EGL\n");
      return 1;
   }
   int (*info)(uint64_t *, uint32_t *, uint64_t *) =
      (int (*)(uint64_t *, uint32_t *, uint64_t *))dlsym(RTLD_DEFAULT, "pnd_es2_refresh_info");
   int (*frame)(uint32_t, void *) = (int (*)(uint32_t, void *))dlsym(RTLD_DEFAULT, "pnd_es2_frame_info");
   int (*wait)(uint32_t) = (int (*)(uint32_t))dlsym(RTLD_DEFAULT, "pnd_es2_wait_before_refresh");
   if (!info || !frame || !wait) {
      printf("a call is not there\n");
      return 1;
   }
   if (dlsym(RTLD_DEFAULT, "pnd_gl_refresh_info")) {
      printf("the GL driver's names are visible\n");
      return 1;
   }
   const int ok = !info(NULL, NULL, NULL) && !frame(0, NULL) && !wait(5000);
   printf("without a screen: %s\n", ok ? "right" : "WRONG");
   eglTerminate(d);
   return !ok;
}
