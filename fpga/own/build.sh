#!/bin/bash
# build.sh - Build Pinedra's core in our own framework with Quartus 17.0 in Docker.
#
# Runs on the build server, in fpga/own (doc/TIMING.md section 5; never a local full build):
#   ./build.sh syn     analysis & synthesis only (a fast check)
#   ./build.sh fit     through fitter and timing analysis
#   ./build.sh asm     the whole compile: output_files/Pinedra.rbf
#   ./build.sh clean   remove what a build leaves (through docker: its files are root's)
#   ./build.sh confstr FILE ...
#                      after asm: a core per string file (../confstr/*.txt: a game's name and OSD
#                      lines) from the finished compile, the content of its string's memory block
#                      replaced (quartus_cdb --update_mif, quartus_asm): output_files/NAME.rbf, NAME
#                      what ../mkconfstr.py prints for the file, the same placement and timing
#   ./build.sh cores   after asm: every core of ../confstr/cores.txt so, ../confstr/pinedra.txt with
#                      the name of each as the core's: output_files/cores/NAME.rbf, and beside them,
#                      once every one is made, compile-db.tgz
#   ./build.sh keep    that archive alone, from a finished compile
#
# With the macro PND_ES2 in Pinedra.qsf (the OpenGL ES 2.0 profile, doc/SPEC_ES2.md section 8) every string has the
# profile's version, its plain name is "Pinedra ES2", and cores makes the cores of ../confstr/cores_es2.txt.
#
# syn, fit and asm make cfgstr.mif from ../confstr/pinedra.txt first (conf_rom.sv's content)
# and yc_sin.mif with mk_yc_sin.py (the colour encoder's sine, yc_enc.sv), and in the container
# ip/pll_core_one.v from the Quartus installation's file (ip/pll_one.sh).
#
# confstr, cores and keep take a finished compile only, one that passes asm's checks (the string
# and the sine read from their files, every clock met): no released core comes from a compile that
# failed timing. However confstr or cores ends (done, a core that could not be made, an
# interrupt), the compile is left as it was found: Pinedra.rbf the compile's own again, cfgstr.mif
# and the compiled design with the plain string of ../confstr/pinedra.txt.
#
# compile-db.tgz is the compile itself (db/, incremental_db/, output_files/ without cores/, the two
# memory files, the project file): a core for another name later needs it, and the build
# directories do not stay (seed sweeps reuse them). It stays with the cores wherever they are
# kept. To use it later: unpack it into fpga/own of a tree with the same sources and run confstr
# or cores there.
#
# Exit codes: 1 no RBF or a build error, 2 an RBF but timing failed; 130 confstr or cores
# interrupted. ALLOW_TIMING_FAIL=1 lets a compile that failed timing through (bring-up only).

set -e
PROJECT="Pinedra"
IMAGE="ryanfb/quartus-mister:latest"
QUARTUS_BIN="/opt/intelFPGA_lite/17.0/quartus/bin"
PLL_CORE="/opt/intelFPGA_lite/17.0/ip/altera/altera_pll_reconfig/altera_pll_reconfig_core.v"
WORKDIR="/work"
# with the macro PND_ES2 in Pinedra.qsf, the OpenGL ES 2.0 profile's core: its name and its version in the string
ES2=
grep -q '^set_global.*VERILOG_MACRO "PND_ES2=1"' ${PROJECT}.qsf && ES2=--es2

# the repository's root is mounted (the core's RTL is in ../../rtl)
run_quartus() {
    docker run --rm -v "$(cd ../.. && pwd):${WORKDIR}" -w "${WORKDIR}/fpga/own" "${IMAGE}" \
        bash -c "export PATH=${QUARTUS_BIN}:\$PATH && $1"
}

# after synthesis, the ES 2.0 profile: back to the mode for speed, which the fitter then reads from Pinedra.qsf
FIT_SETTINGS=off
fit_mode() {
    [ -n "$ES2" ] || return 0
    sed -i 's/^\(set_global_assignment -name OPTIMIZATION_MODE\) .*/\1 "HIGH PERFORMANCE EFFORT"/' ${PROJECT}.qsf
    FIT_SETTINGS=on
}

check_confstr() {
    grep -q "cfgstr.mif" "output_files/${PROJECT}.map.rpt" && return 0
    echo "=== the configuration string's ROM is not read from cfgstr.mif (conf_rom.sv) ==="
    return 1
}

# without its sine the colour encoder gives a picture without colour, and nothing else shows it
check_sine() {
    grep -q "yc_sin.mif .*Memory Initialization File" "output_files/${PROJECT}.map.rpt" && return 0
    echo "=== the colour encoder's sine is not read from yc_sin.mif (yc_enc.sv) ==="
    return 1
}

check_timing() {
    local summary="output_files/${PROJECT}.sta.summary"
    if [ ! -f "${summary}" ]; then
        echo "=== No STA summary (${summary}): timing NOT verified ==="
        return 1
    fi
    if grep -q '^Slack *: *-' "${summary}"; then
        echo "=== TIMING FAILED: negative slack in ${summary} ==="
        grep -B1 '^Slack *: *-' "${summary}" | sed 's/^/    /'
        [ "${ALLOW_TIMING_FAIL:-0}" = "1" ] && { echo "=== ALLOW_TIMING_FAIL=1: continuing ==="; return 0; }
        return 1
    fi
    echo "=== Timing clean: no negative slack ==="
}

# The compile as it was found, however confstr or cores ends: its own Pinedra.rbf from the copy
# made before the first core, the plain string in cfgstr.mif and in the compiled design. The copy
# is removed last, when all of that is done: one that is still there says a run was cut off before
# this, and the next run starts with it (check_compile). A signal or a closed output does not stop
# it. Pinedra.sof and the assembler's report stay the last core's.
held=0
put_back() {
    [ "${held}" = 1 ] || return 0
    held=0
    [ -f output_files/${PROJECT}.rbf.keep ] || return 0
    (
        set +e
        trap '' INT TERM HUP PIPE
        python3 ../mkconfstr.py $ES2 ../confstr/pinedra.txt cfgstr.mif > /dev/null && \
        run_quartus "cp -p output_files/${PROJECT}.rbf.keep output_files/${PROJECT}.rbf && \
                     quartus_cdb ${PROJECT} -c ${PROJECT} --update_mif > output_files/confstr.back.log 2>&1 && \
                     grep -q 'Processed Memory Initialization File .*cfgstr.mif' output_files/confstr.back.log && \
                     rm -f output_files/${PROJECT}.rbf.keep" && \
        { echo "=== the compile is as it was found: its own ${PROJECT}.rbf, the plain string ==="; exit 0; }
        echo "=== THE COMPILE IS NOT AS IT WAS FOUND: ${PROJECT}.rbf or the string in the compile may be a game's"
        echo "    (output_files/confstr.back.log). output_files/${PROJECT}.rbf.keep is the compile's own file;"
        echo "    the next confstr, cores or keep starts by putting it back ==="
        exit 1
    )
}

# confstr, cores and keep take a finished compile only: its RBF, and asm's checks once more. The
# sine's file has to be here still (--update_mif reads every memory file of the design, and the
# archive holds it), and the plain string has to be there to put back.
check_compile() {
    [ -f output_files/${PROJECT}.rbf ] || [ -f output_files/${PROJECT}.rbf.keep ] \
        || { echo "=== no ${PROJECT}.rbf: build asm first ==="; exit 1; }
    check_confstr || exit 1
    check_sine || exit 1
    check_timing || { echo "=== the compile did not pass timing: nothing is made from it ==="; exit 2; }
    [ -f yc_sin.mif ] || { echo "=== no yc_sin.mif: the compile's own is needed (asm makes it) ==="; exit 1; }
    python3 ../mkconfstr.py $ES2 ../confstr/pinedra.txt /dev/null > /dev/null \
        || { echo "=== ../confstr/pinedra.txt gives no string ==="; exit 1; }
    if [ -f output_files/${PROJECT}.rbf.keep ]; then
        echo "=== an earlier run was cut off before it put the compile back: that first ==="
        held=1
        put_back || exit 1
    fi
}

# swap OUT [--name N] FILE: the string of FILE into the compile, the core as output_files/OUT.rbf
# (OUT empty: under the name mkconfstr.py prints)
swap() {
    local out=$1; shift
    local name to
    name=$(python3 ../mkconfstr.py $ES2 "$@" cfgstr.mif) \
        || { echo "=== ${out:-$1}: mkconfstr.py made no string ==="; exit 1; }
    # the file's name as the container's shell takes it, whatever a name holds (a space, an apostrophe)
    to=$(printf '%q' "output_files/${out:-$name}.rbf")
    run_quartus "quartus_cdb ${PROJECT} -c ${PROJECT} --update_mif > output_files/confstr.log 2>&1 && \
                 grep -q 'Processed Memory Initialization File .*cfgstr.mif' output_files/confstr.log && \
                 quartus_asm --read_settings_files=off --write_settings_files=off ${PROJECT} -c ${PROJECT} \
                     >> output_files/confstr.log 2>&1 && \
                 cp output_files/${PROJECT}.rbf ${to}" \
        || { echo "=== ${name} not made: update_mif did not read cfgstr.mif, or asm failed (output_files/confstr.log) ==="; exit 1; }
    echo "=== ${name}: output_files/${out:-$name}.rbf ==="
}

# the finished compile as output_files/cores/compile-db.tgz (in the container: its files are
# root's); none stays that could not be made whole
keep_compile() {
    run_quartus "mkdir -p output_files/cores && \
                 tar czf output_files/cores/compile-db.tgz --exclude=output_files/cores \
                     db incremental_db output_files cfgstr.mif yc_sin.mif ${PROJECT}.qsf && \
                 chmod a+r output_files/cores/compile-db.tgz || { rm -f output_files/cores/compile-db.tgz; false; }" \
        || { echo "=== could not archive the compile ==="; exit 1; }
    echo "=== the compile: output_files/cores/compile-db.tgz ($(stat -c%s output_files/cores/compile-db.tgz) bytes) ==="
}

case "${1:-asm}" in
    syn|fit|asm)
        python3 ../mkconfstr.py $ES2 ../confstr/pinedra.txt cfgstr.mif > /dev/null
        python3 mk_yc_sin.py yc_sin.mif
        run_quartus "ip/pll_one.sh ${PLL_CORE} ip/pll_core_one.v"
        # with the macro PND_ES2 in Pinedra.qsf, the OpenGL ES 2.0 profile: its files and tables (doc/SPEC_ES2.md §8)
        if [ -n "$ES2" ]; then
            sed -i 's/QIP_FILE files.qip/QIP_FILE files_es2.qip/' ${PROJECT}.qsf
            python3 ../../rtl/es2/setup_prog.py . > /dev/null
            PYTHONPATH=../../model python3 -c "from pinedra.es2.scalar import write_table; write_table('sh_scalar.hex')"
            # the profile's core fills the chip: synthesis for area, which the mode for speed would overrule, then the
            # fitter in that mode (fit_mode below) and with more placement effort
            sed -i -e 's/^\(set_global_assignment -name OPTIMIZATION_MODE\) .*/\1 BALANCED/' \
                -e 's/^\(set_global_assignment -name OPTIMIZATION_TECHNIQUE\) .*/\1 AREA/' \
                -e 's/^\(set_global_assignment -name PLACEMENT_EFFORT_MULTIPLIER\) .*/\1 4.0/' ${PROJECT}.qsf
        fi ;;
esac

case "${1:-asm}" in
    syn)
        run_quartus "quartus_map --read_settings_files=on --write_settings_files=off ${PROJECT} -c ${PROJECT}"
        check_confstr || exit 1
        check_sine || exit 1
        ;;
    fit)
        run_quartus "quartus_map --read_settings_files=on --write_settings_files=off ${PROJECT} -c ${PROJECT}"
        fit_mode
        run_quartus "quartus_fit --read_settings_files=${FIT_SETTINGS} --write_settings_files=off ${PROJECT} -c ${PROJECT} && \
                     quartus_sta ${PROJECT} -c ${PROJECT}"
        check_confstr || exit 1
        check_sine || exit 1
        check_timing
        ;;
    asm)
        run_quartus "quartus_map --read_settings_files=on --write_settings_files=off ${PROJECT} -c ${PROJECT}"
        fit_mode
        run_quartus "quartus_fit --read_settings_files=${FIT_SETTINGS} --write_settings_files=off ${PROJECT} -c ${PROJECT} && \
                     quartus_asm --read_settings_files=off --write_settings_files=off ${PROJECT} -c ${PROJECT} && \
                     quartus_sta ${PROJECT} -c ${PROJECT}"
        [ -f output_files/${PROJECT}.rbf ] || { echo "=== Build failed: no RBF ==="; exit 1; }
        check_confstr || exit 1
        check_sine || exit 1
        check_timing || { echo "=== RBF exists but timing failed ==="; exit 2; }
        echo "=== Build successful: output_files/${PROJECT}.rbf ($(stat -c%s output_files/${PROJECT}.rbf) bytes) ==="
        ;;
    confstr|cores)
        # output_files/ is root's (the container's): its files are handled in the container
        mode=$1; shift
        [ "$mode" = cores ] || [ $# -gt 0 ] || { echo "Usage: $0 confstr FILE ..."; exit 1; }
        # every end goes through put_back; a signal waits for the container that is running
        trap 'st=$?; put_back || st=1; exit ${st}' EXIT
        trap 'echo "=== interrupted ==="; exit 130' INT TERM HUP
        check_compile
        # every string of the run can be made: once the compile is touched only Quartus can fail
        if [ "$mode" = cores ]; then
            names=()
            list=../confstr/cores${ES2:+_es2}.txt
            while IFS= read -r n || [ -n "$n" ]; do
                case "$n" in '' | '#'*) continue ;; esac
                python3 ../mkconfstr.py $ES2 --name "$n" ../confstr/pinedra.txt /dev/null > /dev/null \
                    || { echo "=== $list: no core can have the name '$n' ==="; exit 1; }
                names+=("$n")
            done < "$list"
            [ ${#names[@]} -gt 0 ] || { echo "=== $list names no core ==="; exit 1; }
            # no archive of an earlier run beside the cores of this one: it comes when all are made
            first="mkdir -p output_files/cores && rm -f output_files/cores/compile-db.tgz && "
        else
            for f in "$@"; do
                python3 ../mkconfstr.py $ES2 "$f" /dev/null > /dev/null \
                    || { echo "=== $f: mkconfstr.py makes no string of it ==="; exit 1; }
            done
            first=""
        fi
        # the compile's own file beside itself, whole before it has the name put_back looks for
        held=1
        run_quartus "${first}cp -p output_files/${PROJECT}.rbf output_files/${PROJECT}.rbf.part && \
                     mv output_files/${PROJECT}.rbf.part output_files/${PROJECT}.rbf.keep" \
            || { echo "=== could not copy the compile's own ${PROJECT}.rbf ==="; exit 1; }
        if [ "$mode" = cores ]; then
            for n in "${names[@]}"; do swap "cores/$n" --name "$n" ../confstr/pinedra.txt; done
        else
            for f in "$@"; do swap "" "$f"; done
        fi
        put_back || exit 1
        if [ "$mode" = cores ]; then
            echo "=== ${#names[@]} cores in output_files/cores ==="
            keep_compile
        fi
        ;;
    keep)
        check_compile
        keep_compile
        ;;
    clean)
        run_quartus "rm -rf db incremental_db output_files greybox_tmp *.qws *.rpt *.done *.smsg *.pin *.jdi cfgstr.mif yc_sin.mif ip/pll_core_one.v"
        ;;
    *)
        echo "Usage: $0 {syn|fit|asm|clean|confstr FILE ...|cores|keep}"; exit 1 ;;
esac
