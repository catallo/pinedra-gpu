/* mfgpu2: the ES2 profile's GPU (doc/SPEC_ES2.md) as a C library, for the ES2 driver's PC build and its checks. It gives
   exactly the results of the Python model in model/pinedra/es2, which it follows file by file
   (tests/test_es2_c.py). Host only: nothing of it goes into a library for the MiSTer. */
#ifndef MFGPU2_H
#define MFGPU2_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

struct mfgpu2;
struct mfgpu2_stats {
    uint64_t triangles, culled, quads, pixels, killed, instructions, frames;
};
enum { MFGPU2_OK, MFGPU2_BAD_PACKET, MFGPU2_BAD_ADDRESS, MFGPU2_BAD_PROGRAM, MFGPU2_NO_MEMORY };

/* mem stays the caller's. Addresses in packets count from its start. */
struct mfgpu2 *mfgpu2_new(void *mem, size_t size);
void mfgpu2_free(struct mfgpu2 *);
/* Runs whole packets and returns when they are done. State stays for the next call. Returns the first error since mfgpu2_new; an access outside
   mem reads 0 and writes nothing. */
int mfgpu2_run(struct mfgpu2 *, const uint32_t *words, size_t count);
const struct mfgpu2_stats *mfgpu2_get_stats(const struct mfgpu2 *);
#ifdef __cplusplus
}
#endif
#endif
