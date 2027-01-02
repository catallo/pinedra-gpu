#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# build_in_image.sh - build.sh's part in the pinedra-arm image: WORKDIR at /w (Mesa's release checked there), the
# repository at /repo, WHAT arm, host or all, MESA the release's name.
set -e
E=/w/es2; S=$E/$MESA; D=$S/src/gallium/drivers/pinedra
mkdir -p $E
# the release, unpacked once and patched by hook.py (it changes each file only once)
if [ ! -f $S/.unpacked ]; then rm -rf $S; tar xf /w/$MESA.tar.xz -C $E; touch $S/.unpacked; fi
python3 -B /repo/driver/es2/hook.py $S
# the driver, the device layer, the overlay (hud_core.c) and the C model: copied where they changed, so that ninja rebuilds only those
python3 -B /repo/model/es2_c/gen_tables.py $E/tables.h.new
mkdir -p $D
for f in /repo/driver/es2/pinedra/* /repo/driver/src/dev.c /repo/driver/src/dev.h /repo/driver/src/hud_core.c \
         /repo/driver/src/hud_core.h /repo/driver/src/hud_font.h /repo/driver/src/swap_rule.h /repo/driver/src/osd.c \
         /repo/driver/src/osd.h /repo/driver/src/refresh.c /repo/driver/src/refresh.h /repo/driver/src/tv.c \
         /repo/driver/src/tv.h /repo/driver/src/cpu.c /repo/driver/src/cpu.h /repo/driver/src/cpu_clock.h \
         /repo/driver/include/pinedra_area.h /repo/model/es2_c/pnd_es2.c \
         /repo/model/es2_c/pnd_es2.h $E/tables.h.new; do
    n=${f##*/}; n=${n%.new}; cmp -s $f $D/$n || cp $f $D/$n
done
rm $E/tables.h.new

# arm-linux-gnueabihf-pkg-config: the armhf .pc files only
cat > $E/arm-pkg-config << 'X'
#!/bin/sh
PKG_CONFIG_LIBDIR=/usr/lib/arm-linux-gnueabihf/pkgconfig:/usr/share/pkgconfig exec pkg-config "$@"
X
chmod +x $E/arm-pkg-config
cat > $E/arm.txt.new << X
[binaries]
c = 'arm-linux-gnueabihf-gcc'
cpp = 'arm-linux-gnueabihf-g++'
ar = 'arm-linux-gnueabihf-ar'
strip = 'arm-linux-gnueabihf-strip'
pkgconfig = '$E/arm-pkg-config'
[host_machine]
system = 'linux'
cpu_family = 'arm'
cpu = 'armv7'
endian = 'little'
[built-in options]
c_args = ['-mcpu=cortex-a9', '-mfpu=neon', '-mfloat-abi=hard']
cpp_args = ['-mcpu=cortex-a9', '-mfpu=neon', '-mfloat-abi=hard']
X
# the cross file only where it changed: meson configures again when it is newer than the build
cmp -s $E/arm.txt.new $E/arm.txt && rm $E/arm.txt.new || mv $E/arm.txt.new $E/arm.txt

# one build: meson setup the first time, ninja every time; the log in WORKDIR/es2/ninja-T.log
build() {
    T=$1; shift
    [ -f $E/build-$T/build.ninja ] || meson setup $E/build-$T $S --prefix=$E/inst-$T --libdir=lib -Dbuildtype=release \
        -Db_ndebug=true -Dgallium-drivers=swrast,pinedra -Ddri-drivers= -Dvulkan-drivers= -Dplatforms= -Dglx=disabled \
        -Degl=enabled -Degl-native-platform=surfaceless -Dgles1=enabled -Dgles2=enabled -Dllvm=disabled -Dglvnd=false \
        -Dgbm=disabled -Ddri3=disabled -Dopengl=true -Dzstd=disabled -Dvalgrind=disabled -Dlibunwind=disabled \
        -Dgallium-xa=disabled -Dgallium-vdpau=disabled -Dgallium-va=disabled -Dshared-glapi=enabled "$@" \
        > $E/meson-$T.log 2>&1 || { tail -30 $E/meson-$T.log; exit 1; }
    if ! ninja -C $E/build-$T install > $E/ninja-$T.log 2>&1; then
        grep -E "error|FAILED" -A6 $E/ninja-$T.log | head -60
        exit 1
    fi
    tail -1 $E/ninja-$T.log
    if grep -q "drivers/pinedra.*warning" $E/ninja-$T.log; then
        grep -A4 "drivers/pinedra.*warning" $E/ninja-$T.log | head -40; echo "the driver has warnings"; exit 1
    fi
}

if [ $WHAT != host ]; then
    build arm --cross-file $E/arm.txt
    O=$E/arm/lib; mkdir -p $O; cd $E/inst-arm/lib
    cp -L libEGL.so.1 libGLESv1_CM.so.1 libGLESv2.so.2 libglapi.so.0 dri/swrast_dri.so \
        /usr/lib/arm-linux-gnueabihf/libdrm.so.2 $O/
    arm-linux-gnueabihf-strip --strip-unneeded $O/*
    # the licence texts that go wherever these libraries go (Mesa's and libdrm's ask for it)
    N=$E/arm/licenses; mkdir -p $N
    cp $S/docs/license.rst $N/LICENSE-Mesa.txt
    cp /usr/share/doc/libdrm2/copyright $N/LICENSE-libdrm.txt
    # the start animation as a program (splash.c: the GL driver's animation, drawn with OpenGL ES 1.1), beside lib/
    arm-linux-gnueabihf-gcc -O2 -std=gnu11 -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard -Wall -Wextra -Werror \
        -DDRIVER_VERSION="\"$(cat /repo/driver/VERSION)\"" -I$E/inst-arm/include /repo/driver/es2/splash.c \
        -o $E/arm/splash -L$E/inst-arm/lib -Wl,-rpath-link,$E/inst-arm/lib \
        -Wl,-rpath-link,/usr/lib/arm-linux-gnueabihf -lEGL -lGLESv1_CM -ldl -lm
    arm-linux-gnueabihf-strip $E/arm/splash
    ls -l $O $N $E/arm/splash
fi

if [ $WHAT != arm ]; then
    build host
    O=$E/host; B=$E/build-host; mkdir -p $O; rm -rf $O/lib; cp -a $E/inst-host/lib $O/lib
    gcc -O2 -std=gnu11 -Wall -I$E/inst-host/include /repo/driver/es2/tests/scenes.c -o $O/scenes \
        -L$O/lib -lEGL -lGLESv2 -lm
    gcc -O2 -std=gnu11 -Wall -I$E/inst-host/include /repo/driver/es2/tests/scaler.c -o $O/scaler \
        -L$O/lib -lEGL -lGLESv2 -lm
    gcc -O2 -std=gnu11 -Wall -I$E/inst-host/include /repo/driver/es2/tests/depth.c -o $O/depth \
        -L$O/lib -lEGL -lGLESv2 -lm
    gcc -O2 -std=gnu11 -Wall -I$E/inst-host/include /repo/driver/es2/tests/alpha.c -o $O/alpha \
        -L$O/lib -lEGL -lGLESv2 -lm
    gcc -O2 -std=gnu11 -Wall -I$E/inst-host/include /repo/driver/es2/tests/overlay.c -o $O/overlay \
        -L$O/lib -lEGL -lGLESv2 -lm
    gcc -O2 -std=gnu11 -Wall -I$E/inst-host/include /repo/driver/es2/tests/cmap.c -o $O/cmap \
        -L$O/lib -lEGL -lGLESv2 -lm
    gcc -O2 -std=gnu11 -Wall -Wextra -Werror -I$E/inst-host/include /repo/driver/es2/tests/clip.c -o $O/clip \
        -L$O/lib -lEGL -lGLESv2
    gcc -O2 -std=gnu11 -Wall -I$E/inst-host/include /repo/driver/es2/tests/verts.c -o $O/verts \
        -L$O/lib -lEGL -lGLESv2 -lm
    gcc -O2 -std=gnu11 -Wall -I$E/inst-host/include /repo/driver/es2/tests/equal.c -o $O/equal \
        -L$O/lib -lEGL -lGLESv2 -lm
    gcc -O2 -std=gnu11 -Wall -I$E/inst-host/include /repo/driver/es2/tests/again.c -o $O/again \
        -L$O/lib -lEGL -lGLESv2 -lm
    gcc -O2 -std=gnu11 -Wall -I$E/inst-host/include /repo/driver/es2/tests/stream.c -o $O/stream \
        -L$O/lib -lEGL -lGLESv2 -lm
    gcc -O2 -std=gnu11 -Wall -I$E/inst-host/include /repo/driver/es2/tests/states.c -o $O/states \
        -L$O/lib -lEGL -lGLESv2
    gcc -O2 -std=gnu11 -Wall -I$E/inst-host/include /repo/driver/es2/tests/calls.c -o $O/calls \
        -L$O/lib -lEGL -lGLESv2 -lm
    gcc -O2 -std=gnu11 -Wall -Wextra -Werror -I$E/inst-host/include /repo/driver/es2/tests/osd.c -o $O/osd \
        -L$O/lib -lEGL -ldl
    gcc -O2 -std=gnu11 -Wall -Wextra -Werror -I$E/inst-host/include /repo/driver/es2/tests/refresh.c -o $O/refresh \
        -L$O/lib -lEGL -ldl
    gcc -O2 -std=gnu11 -Wall -I$E/inst-host/include /repo/driver/es2/tests/pages.c -o $O/pages \
        -L$O/lib -lEGL -lGLESv2 -lm
    gcc -O2 -std=gnu11 -Wall -I$E/inst-host/include /repo/driver/es2/tests/skin.c -o $O/skin \
        -L$O/lib -lEGL -lGLESv2 -lm
    gcc -O2 -std=gnu11 -Wall -Wextra -Werror -I$E/inst-host/include /repo/driver/es2/tests/sprites.c -o $O/sprites \
        -L$O/lib -lEGL -lGLESv2
    gcc -O2 -std=gnu11 -Wall -Wextra -Werror -I$E/inst-host/include /repo/driver/es2/tests/uploads.c -o $O/uploads \
        -L$O/lib -lEGL -lGLESv2 -lm
    gcc -O2 -std=gnu11 -Wall -Wextra -Werror -I$E/inst-host/include /repo/driver/es2/tests/upload_order.c -o $O/upload_order \
        -L$O/lib -lEGL -lGLESv2
    gcc -O2 -std=gnu11 -Wall -I$E/inst-host/include /repo/driver/es2/tests/extensions.c -o $O/extensions \
        -L$O/lib -lEGL -lGLESv2 -lm
    gcc -O2 -std=gnu11 -Wall -Wextra -Werror -DDRIVER_VERSION="\"$(cat /repo/driver/VERSION)\"" \
        -I$E/inst-host/include /repo/driver/es2/splash.c -o $O/splash -L$O/lib -lEGL -lGLESv1_CM -ldl -lm
    gcc -O2 -DHAVE_PTHREAD -DHAVE_STRUCT_TIMESPEC -D_GNU_SOURCE -DHAVE_ENDIAN_H -DUTIL_ARCH_LITTLE_ENDIAN=1 \
        -DUTIL_ARCH_BIG_ENDIAN=0 -I$D -I$S/include -I$S/src -I$S/src/gallium/include -I$S/src/gallium/auxiliary \
        -I$B/src /repo/driver/es2/tests/mf_compile_test.c $D/mf_compile.c -o $O/mf_compile_test \
        -Wl,--start-group $B/src/gallium/auxiliary/libgallium.a $(find $B/src/util -name "lib*.a") -Wl,--end-group \
        -lm -lpthread -lz -ldl
    ls -l $O
fi
