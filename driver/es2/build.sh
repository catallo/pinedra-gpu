#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# build.sh - The ES2 profile's driver: Mesa 21.3.9 with the pinedra Gallium driver (driver/es2/pinedra), built in the
# pinedra-arm docker image (driver/docker/Dockerfile):
#
#     driver/es2/build.sh WORKDIR [arm|host|all]
#
# arm, the default: the MiSTer's libraries in WORKDIR/es2/arm/lib/: libEGL.so.1, libGLESv2.so.2, libGLESv1_CM.so.1,
# libglapi.so.0 and swrast_dri.so (Gallium's softpipe and pinedra; GALLIUM_DRIVER=pinedra chooses this driver), with
# the image's libdrm.so.2, which the MiSTer lacks. The driver finds the core through driver/src/dev.c. Beside them in
# WORKDIR/es2/arm/licenses/: Mesa's and libdrm's licence texts, to ship with the libraries. And WORKDIR/es2/arm/splash,
# the start animation as a program (splash.c), which a game's start script runs before the game.
#
# host: the PC build, in which the ES2 profile's model in C (model/es2_c, GPL 3) takes the core's place
# (PND_ES2_GPU=model), and the checks' programs: WORKDIR/es2/host/ (lib/, mf_compile_test, scenes). tests/run.sh runs
# the checks on it.
#
# Mesa's release is downloaded once into WORKDIR and checked against its SHA-256; hook.py adds the driver to an
# unpacked copy. Each build keeps its folder in WORKDIR, so a second run rebuilds only what changed. PND_IMAGE names
# another image than pinedra-arm.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
WHAT=${2:-arm}
case $WHAT in arm | host | all) ;; *) echo "build.sh WORKDIR [arm|host|all]" >&2; exit 2 ;; esac
mkdir -p "$1"
W=$(cd "$1" && pwd)
MESA=mesa-21.3.9
MESA_SHA256=91fe6f20339884e37a7c47bfba42fb1cd397512c9ed5ad423de369f047cd8b5c
MESA_URL=https://archive.mesa3d.org/older-versions/21.x/$MESA.tar.xz

sha256() { if command -v sha256sum > /dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
if [ ! -f "$W/$MESA.tar.xz" ]; then
    # the server does not always answer: a try gives up after 30 s, and there are up to 6
    curl -sSfL --connect-timeout 30 --retry 5 --retry-delay 10 --retry-all-errors -o "$W/$MESA.tar.xz.part" "$MESA_URL"
    mv "$W/$MESA.tar.xz.part" "$W/$MESA.tar.xz"
fi
if [ "$(sha256 "$W/$MESA.tar.xz")" != $MESA_SHA256 ]; then
    echo "build.sh: $W/$MESA.tar.xz is not Mesa 21.3.9's release (SHA-256), remove it" >&2
    exit 1
fi

docker run --rm -u "$(id -u):$(id -g)" -e WHAT="$WHAT" -e MESA=$MESA -v "$W:/w" -v "$REPO:/repo:ro" -w /w \
    "${PND_IMAGE:-pinedra-arm}" bash /repo/driver/es2/build_in_image.sh
