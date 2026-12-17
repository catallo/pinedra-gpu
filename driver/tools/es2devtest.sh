#!/bin/bash
# es2devtest.sh - the host check of the device layer for the ES2 profile's core (after `make host`):
# tools/es2devtest.c, emulated. Status 0 when all of it holds.
cd "$(dirname "$0")/.." || exit 1
B=build/host/es2devtest
[ -x $B ] || { echo "es2devtest.sh: no $B (make host)"; exit 1; }
$B
