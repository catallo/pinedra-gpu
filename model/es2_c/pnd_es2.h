/* pnd_es2: the ES2 profile's GPU (doc/SPEC_ES2.md) as a C library, for the ES2 driver's PC build and its checks. It gives
   exactly the results of the Python model in model/pinedra/es2, which it follows file by file
   (tests/test_es2_c.py). Host only: nothing of it goes into a library for the MiSTer. */
#ifndef PND_ES2_H
#define PND_ES2_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

struct pnd_es2;
struct pnd_es2_stats {
    uint64_t triangles, culled, quads, pixels, killed, instructions, frames;
    uint64_t kept; /* tiles the clear map left in memory (SPEC_ES2 §7) */
    uint64_t same; /* tiles whose signature was the map's: not written (level 6) */
    uint64_t vertices; /* computed by VERTS (level 11) */
};
enum { PND_ES2_OK, PND_ES2_BAD_PACKET, PND_ES2_BAD_ADDRESS, PND_ES2_BAD_PROGRAM, PND_ES2_NO_MEMORY };

/* mem stays the caller's. Addresses in packets count from its start. */
struct pnd_es2 *pnd_es2_new(void *mem, size_t size);
void pnd_es2_free(struct pnd_es2 *);
/* Runs whole packets and returns when they are done. State stays for the next call. Returns the first error since pnd_es2_new; an access outside
   mem reads 0 and writes nothing. */
int pnd_es2_run(struct pnd_es2 *, const uint32_t *words, size_t count);
const struct pnd_es2_stats *pnd_es2_get_stats(const struct pnd_es2 *);
#ifdef __cplusplus
}
#endif
#endif
