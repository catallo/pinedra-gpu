"""OpenGL 1.x / ES 1.1 fixed-function front end: the driver's state machine in
model form.  It turns GL calls into Pinedra command streams for the reference
model (host side of the split in SPEC §4.1)."""

from .driver import Driver          # noqa: F401
