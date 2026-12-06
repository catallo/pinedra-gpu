# Naming decision: Pinedra GPU

We have chosen **Pinedra GPU** as the name of our free and open-source FPGA GPU
project. **Pinedra** is the short form.

## Where the name comes from

Pinedra blends two graphics-related references:

- **Pineda**: a tribute to Juan Pineda, whose 1988 paper *A Parallel Algorithm
  for Polygon Rasterization* introduced an influential edge-function approach
  to rasterization. Its incremental arithmetic and parallel-friendly structure
  make it particularly relevant to hardware graphics.
- **Polyhedra**: a reference to three-dimensional geometry, the objects a
  graphics processor ultimately helps render.

It is a coined name, not an acronym.

## Pronunciation

"Pin-eh-dra": the "Pi" as in Pinterest, not as in Raspberry Pi. The player
guide (`release/README.md`, right below its first paragraph) says the same.

## Why we chose it

The name connects graphics history with a distinct project identity. It is
short, uses plain ASCII, and works naturally in documentation, repository
names, and code identifiers.

We also considered *Pinedia*, but its NVIDIA resemblance made it feel more
like a vendor pun. Pinedra stands on its own while retaining the Pineda
tribute. Adding *GPU* makes the project's purpose immediately clear.

The name should accommodate the whole graphics processor, not just its
rasterizer. It does not imply that every component must implement Pineda's
algorithm or that the project supports any particular graphics API.

## Naming conventions

| | |
|---|---|
| Full project name | Pinedra GPU |
| Short name | Pinedra |
| Repository slug | `pinedra-gpu` |
| Code identifier prefix, where appropriate | `pinedra` |
| Tagline | "A free and open-source GPU for FPGAs." |

Preliminary searches found no obvious exact-name GPU or FPGA project; domain
and trademark availability have not been formally verified. A GitHub search on
2026-10-24 found only unrelated repositories (`pinedrama`, `pinedraw`).
