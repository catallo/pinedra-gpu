"""Pinedra GPU — bit-exact reference model.

This package is the executable form of doc/SPEC.md.  Every module docstring
names the specification section it implements.  Nothing here is optimised
for speed; everything is optimised for being obviously the same thing the
specification says.
"""

__version__ = "0.1.0"

from .gpu import Gpu                      # noqa: F401
from .memory import Memory                # noqa: F401
from .commands import CommandWriter       # noqa: F401
