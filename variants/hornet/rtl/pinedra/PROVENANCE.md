# `rtl/pinedra` — provenance

`input_bridge.sv` and `sync_fifo.sv` are copied unmodified from
[Pinedra GPU SPEC VR2](https://github.com/pinedra-collection/pinedra-gpu-spec-vr2), `rtl/core/`
(LGPL-3.0, `COPYING.LESSER` beside them; the GPL-3.0 it refers to is this repository's `LICENSE`).
Blobs `842836525f3c61206fc985e15c22f324ba8c969c` and `e7be935696dcdbc3fb59a07c1ab330634d7788f6`, the
same at the repository's commit `fe64e72e199b9a6f93d7d8dd1d72954a312d5ac0`.

Used by `rtl/mister/arm_host.sv`. The bridge's debug words are given as zeros, so it writes 0 at
0x2020-0x2037 after each display word; its field word (0x2038) is never written.
