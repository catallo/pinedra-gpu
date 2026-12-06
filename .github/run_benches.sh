#!/bin/bash
# run_benches.sh BENCH ... - the CI's run of Verilator benches (sim/BENCH), each with `make -C sim/BENCH`
# in the Verilator image $VERILATOR_IMAGE. A bench fails when make fails or when it prints a line
# "FAIL" (a few benches end their run normally and say FAIL). Status 0 when every bench passed.
set -u
IMAGE="${VERILATOR_IMAGE:-verilator/verilator:v5.032}"
bad=0
for b in "$@"; do
    echo "::group::sim/$b"
    log=$(mktemp)
    docker run --rm -u "$(id -u):$(id -g)" -e CCACHE_DISABLE=1 -e HOME=/tmp -v "$PWD:/w" -w /w \
        --entrypoint bash "$IMAGE" -c "make -C sim/$b -j$(nproc)" 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    echo "::endgroup::"
    if [ "$rc" -ne 0 ] || grep -qx "FAIL" "$log"; then
        echo "::error::sim/$b failed"
        bad=1
    else
        echo "sim/$b passed"
    fi
    rm -f "$log"
done
exit $bad
