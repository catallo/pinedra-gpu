/* ini_rule.h - MiSTer.ini's direct_video as the driver takes it (glue.c, the fixed frame rate; the host
 * check tools/inirule.c).
 *
 * With direct_video the HDMI socket carries the core's own picture, 15 kHz included, for a DAC and a CRT:
 * MiSTer's main program sets the transmitter up for that and no scaler mode is in play. The driver has no
 * word from the core about it, so it reads the file as main does, as far as it can:
 *
 *   - the last direct_video line counts among those in [MiSTer], in a section named as the core is
 *     (CORE: /tmp/CORENAME's name, the game's own under Pinedra Collection) and in a section whose name
 *     begins with "Pinedra" (the core's own name, and Pinedra Collection's rule for the same question);
 *     a * in a section's name ends the part that is compared, as main has it;
 *   - 1 is direct video. 2 lets main decide by the DAC's EDID, which the driver cannot repeat: taken as
 *     direct video too, the side on which a CRT keeps its picture (a TV with 2 in the file keeps its
 *     mode at a fixed frame rate, and the swap waits for its refreshes);
 *   - not looked at: [arcade], [video=...] sections and the files main includes, and a second MiSTer.ini
 *     chosen in MiSTer's menu.
 *
 * 1 with direct_video, 0 without or without a file. */
#ifndef PND_INI_RULE_H
#define PND_INI_RULE_H
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

/* whether the section whose name starts at P (after its '[') is one for the core called CORE (NULL: none) */
static inline int pnd_ini_section(const char *p, const char *core)
{
    char name[128];
    size_t n = strcspn(p, "]\r\n"), k;
    if (n >= sizeof name)
        return 0;
    memcpy(name, p, n);
    name[n] = 0;
    if (!strcasecmp(name, "MiSTer") || !strncasecmp(name, "Pinedra", 7))
        return 1;
    if (!core || !*core)
        return 0;
    k = strcspn(name, "*");
    return name[k] ? !strncasecmp(name, core, k) : !strcasecmp(name, core);
}

static inline int pnd_ini_direct_video(const char *path, const char *core)
{
    static const char key[] = "direct_video";
    FILE *f = path ? fopen(path, "r") : NULL;
    char line[512];
    int in = 0, v = 0;
    if (!f)
        return 0;
    while (fgets(line, sizeof line, f)) {
        char *p = line + strspn(line, " \t");
        if (*p == '[')
            in = pnd_ini_section(p + 1, core);
        else if (in && !strncasecmp(p, key, sizeof key - 1)) {
            p += sizeof key - 1;
            p += strspn(p, " \t");
            if (*p == '=')
                v = atoi(p + 1);
        }
    }
    fclose(f);
    return v != 0;
}

#endif
