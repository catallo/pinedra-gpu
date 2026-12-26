/* inirule.c - MiSTer.ini's direct_video as the driver takes it (../src/ini_rule.h). Built and run on the PC:
 *
 *     cc -std=gnu11 -Wall -Wextra -o /tmp/inirule driver/tools/inirule.c && /tmp/inirule */
#include <stdio.h>
#include <unistd.h>
#include "../src/ini_rule.h"

static int bad;
static char path[64];

static void want(const char *text, const char *core, int exp, const char *what)
{
    FILE *f = fopen(path, "w");
    int got;
    if (!f) {
        printf("FAIL %s: no file to write\n", what), bad++;
        return;
    }
    fputs(text, f);
    fclose(f);
    got = pnd_ini_direct_video(path, core);
    if (got != exp)
        printf("FAIL %s: core %s: %d, expected %d\n", what, core ? core : "none", got, exp), bad++;
}

int main(void)
{
    const char *mvc2 = "p_Marvel vs. Capcom 2";
    snprintf(path, sizeof path, "/tmp/inirule.%d.ini", (int)getpid());
    if (pnd_ini_direct_video("/nonexistent/MiSTer.ini", mvc2) || pnd_ini_direct_video(NULL, mvc2))
        printf("FAIL no file\n"), bad++;
    want("", mvc2, 0, "an empty file");
    want("[MiSTer]\nvideo_mode=8\n", mvc2, 0, "no line");
    want("[MiSTer]\ndirect_video=0\n", mvc2, 0, "0");
    want("[MiSTer]\ndirect_video=1\n", mvc2, 1, "1");
    want("[MiSTer]\r\ndirect_video=1\r\n", mvc2, 1, "1, DOS line ends");
    want("[MiSTer]\ndirect_video=2\n", mvc2, 1, "2, main's own choice by the DAC");
    want("[mister]\n  Direct_Video = 1 ; for the DAC\n", mvc2, 1, "case, blanks, a comment after it");
    want("[MiSTer]\n;direct_video=1\n#direct_video=1\n", mvc2, 0, "commented out");
    want("[MiSTer]\ndirect_video_x=1\n", mvc2, 0, "another key that begins the same");
    want("[MiSTer]\ndirect_video=1\ndirect_video=0\n", mvc2, 0, "the last line counts");
    want("direct_video=1\n[MiSTer]\nvga_scaler=0\n", mvc2, 0, "before any section");
    want("[MiSTer]\ndirect_video=0\n[Genesis]\ndirect_video=1\n", mvc2, 0, "another core's section");
    want("[MiSTer]\ndirect_video=0\n[p_Marvel vs. Capcom 2]\ndirect_video=1\n", mvc2, 1, "the game's own section");
    want("[MiSTer]\ndirect_video=1\n[P_MARVEL VS. CAPCOM 2]\ndirect_video=0\n", mvc2, 0, "the game's own section turns it off");
    want("[MiSTer]\ndirect_video=0\n[p_Marvel*]\ndirect_video=1\n", mvc2, 1, "a section with *");
    want("[MiSTer]\ndirect_video=0\n[p_Capcom*]\ndirect_video=1\n", mvc2, 0, "another game's section with *");
    want("[MiSTer]\ndirect_video=0\n[p_Marvel vs. Capcom 2]\nmain=MiSTer_MVC2\n[MiSTer]\ndirect_video=1\n", mvc2, 1,
         "[MiSTer] a second time");
    want("[MiSTer]\ndirect_video=0\n[Pinedra]\ndirect_video=1\n", mvc2, 1, "the core's own section");
    want("[MiSTer]\ndirect_video=0\n[Pinedra*]\ndirect_video=1\n", NULL, 1, "the core's own section with *, no core name");
    want("[MiSTer]\ndirect_video=0\n[p_Marvel vs. Capcom 2]\ndirect_video=1\n", NULL, 0, "a game's section, no core name");
    want("[MiSTer]\ndirect_video=0\n[video=640x480@60]\ndirect_video=1\n", mvc2, 0, "a video section is not looked at");
    want("[MiSTer]\ndirect_video=0\n[*]\ndirect_video=1\n", mvc2, 1, "a section that is * alone: every core's");
    unlink(path);
    printf(bad ? "inirule: %d FAILED\n" : "inirule: ok\n", bad);
    return bad != 0;
}
