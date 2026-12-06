"""Texture cache simulation (statistics only, TIMING.md §3.6).

The texture cache is a performance structure: it never changes what is
rendered, so it is not part of the specification. This module predicts how
a candidate cache behaves on real frames: it is fed, per quad and texture
stage, the set of 64-byte lines (§8.2 blocks) the quad's bilinear or
trilinear taps touch, in the order the hardware would issue them (tile by
tile, record by record, quad by quad, quads rejected by early Z skipped),
and counts misses for several sizes and associativities at once, plus the
distribution of distinct lines per quad (the tag lookup rate the cache
must sustain).
"""


class SetAssocLRU:
    def __init__(self, size_bytes, ways, line_bytes=64):
        self.sets = size_bytes // line_bytes // ways
        self.ways = ways
        self.tags = [[] for _ in range(self.sets)]      # most recently used first
        self.misses = 0
        self.accesses = 0

    def access(self, line):
        t = self.tags[line % self.sets]
        self.accesses += 1
        if line in t:
            if t[0] != line:
                t.remove(line)
                t.insert(0, line)
            return True
        self.misses += 1
        t.insert(0, line)
        if len(t) > self.ways:
            t.pop()
        return False


# (KB, ways) of the simulated candidates
CONFIGS = ((8, 2), (16, 2), (16, 4), (32, 4), (64, 4))
# histogram buckets of distinct lines per quad and stage
BUCKETS = ((1, 1), (2, 2), (3, 3), (4, 4), (5, 8), (9, 1 << 30))


def stat_keys():
    keys = ["tc_quads", "tc_lines"]
    keys += ["tc_l%d_%s" % (lo, "up" if hi > 64 else str(hi)) for lo, hi in BUCKETS]
    keys += ["tc_miss_%dk%dw" % c for c in CONFIGS]
    return keys


class TexCacheStats:
    def __init__(self):
        self.caches = {c: SetAssocLRU(c[0] * 1024, c[1]) for c in CONFIGS}

    def quad(self, lines, stats):
        """lines: the set of line addresses one quad touches in one stage."""
        n = len(lines)
        stats["tc_quads"] += 1
        stats["tc_lines"] += n
        for lo, hi in BUCKETS:
            if lo <= n <= hi:
                stats["tc_l%d_%s" % (lo, "up" if hi > 64 else str(hi))] += 1
                break
        order = sorted(lines)
        for c, cache in self.caches.items():
            before = cache.misses
            for line in order:
                cache.access(line)
            stats["tc_miss_%dk%dw" % c] += cache.misses - before
