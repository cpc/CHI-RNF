#!/usr/bin/env bash
# Copyright (c) 2026 Customized Parallel Computing (CPC) Group, Tampere University
#
# SPDX-License-Identifier: Apache-2.0
#
# run_all_coverage.sh -- the whole coverage run of README.md in one go:
# IP level (section 1, compressed set), cosim software and tops, system level
# on 1/2/4 cores (section 3) and the union with the exclusions (section 4).
#
# usage: run_all_coverage.sh
#
# Outputs, under OUT:
#   ip/                       run_ip_coverage.sh output (ip_details.txt, ...)
#   bins/c1, c2, c4           programs per core count; c1 also holds test_*
#   cosim/cov-c<N>/           run_cosim_coverage.sh output (details.txt, verdicts.txt)
#   cov_union.txt             IP + cosim union, no exclusions
#   excl_report_union.txt     IP + cosim union with excl_spec.tsv (README section 4)
#   <stage>.log               log per stage
#
# env: QUESTA      Questa install (bin/vsim)                            [required]
#      GEM5_COSIM  gem5_co_simulation checkout, with the local changes of
#                  README section 3          [required for sw, tops, cosim]
#      LIBSOC      SystemC-Components (SCC) install        [required for tops]
#      RV_PREFIX   RISC-V toolchain prefix (gcc 10.2)  [riscv64-unknown-elf-]
#      OUT         output directory                       [<this dir>/out_all]
#      VECSET      IP vector set, full or compressed       [compressed]
#      STAGES      stages to run, in order       ["ip sw tops cosim union"]
#      PAR_JOBS    parallel vsims for the IP sweep       [run_ip_coverage.sh]
#      SIM_NS      simulated time per cosim program, ns            [20000000]
#      WALL        wall-clock limit per cosim program, s               [1500]
#
# The sw stage builds in $GEM5_COSIM/sw/build (as README section 3 does) and
# copies the programs to OUT/bins. test_17/18 (NC loads/stores) are left out:
# they hang on this RTL (no ReadNoSnp).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
RNF="$(cd "$HERE/../../.." && pwd)"
S=$RNF/tb/cosim/scripts
: "${QUESTA:?set QUESTA to the Questa install}"
export QUESTA MTI_VCO_MODE=${MTI_VCO_MODE:-64} PATH="$QUESTA/bin:$PATH"
OUT=${OUT:-$HERE/out_all}; mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"
STAGES=${STAGES:-ip sw tops cosim union}
RV_PREFIX=${RV_PREFIX:-riscv64-unknown-elf-}
export SIM_NS=${SIM_NS:-20000000} WALL=${WALL:-1500}

stage_ip() {
    OUT=$OUT/ip VECSET=${VECSET:-compressed} "$HERE/run_ip_coverage.sh"
}

stage_sw() {
    : "${GEM5_COSIM:?set GEM5_COSIM}"
    cd "$GEM5_COSIM/sw"
    for h in 1 2 4; do
        make -B RV_PREFIX="$RV_PREFIX" HARTS=$h DS_N=16 ds app
        rm -rf "$OUT/bins/c$h"; mkdir -p "$OUT/bins/c$h"
        cp build/ds_*.bin build/app_*.bin "$OUT/bins/c$h/"
    done
    # directed tests: single-hart programs, run on 1 core
    make -B RV_PREFIX="$RV_PREFIX" HARTS=2 all
    cp $(ls build/test_*.bin | grep -v 'test_1[78]') "$OUT/bins/c1/"
}

stage_tops() {
    : "${GEM5_COSIM:?set GEM5_COSIM}" "${LIBSOC:?set LIBSOC}"
    CORES="1 2 4" COVERAGE=1 BRIDGE=1 DW=512 "$S/build_cosim_tops.sh"
}

# One call per core count: run_cosim_coverage.sh writes label cov-c<N> and
# empties its verdicts.txt on every call.
stage_cosim() {
    : "${GEM5_COSIM:?set GEM5_COSIM}"
    for n in 1 2 4; do
        OUTROOT=$OUT/cosim "$S/run_cosim_coverage.sh" $n "$OUT/bins/c$n"
    done
}

stage_union() {
    local d=("$OUT/ip/ip_details.txt" "$OUT"/cosim/cov-c{1,2,4}/details.txt)
    python3 "$HERE/cov_union.py" "${d[@]}" > "$OUT/cov_union.txt"
    python3 "$HERE/excl_report.py" "$HERE/excl_spec.tsv" "${d[@]}" > "$OUT/excl_report_union.txt"
}

for st in $STAGES; do
    declare -F "stage_$st" > /dev/null || { echo "unknown stage: $st" >&2; exit 2; }
    echo "[$(date +%T)] $st -> $OUT/$st.log"
    ( "stage_$st" ) > "$OUT/$st.log" 2>&1 || { echo "[$(date +%T)] $st FAILED, see $OUT/$st.log" >&2; exit 1; }
done
[[ -f $OUT/ip/ip_code_excl.txt ]] && echo "IP code coverage: $OUT/ip/ip_code_excl.txt"
if [[ -f $OUT/ip/ip_cvg.txt ]]; then
    cvg=$(sed -n 's/.*TOTAL COVERGROUP COVERAGE: *\([0-9.]*%\) *COVERGROUP TYPES: *\([0-9]*\).*/\1, \2 covergroup types/p' \
          "$OUT/ip/ip_cvg.txt" | head -1)
    echo "IP functional coverage: ${cvg:-not found} ($OUT/ip/ip_cvg.txt)"
fi
for n in 1 2 4; do
    v=$OUT/cosim/cov-c$n/verdicts.txt
    [[ -f $v ]] && echo "cosim c$n: $(grep -c "^cov-c$n .* PASS " "$v" || true)/$(grep -c "^cov-c$n " "$v") PASS"
done
[[ -f $OUT/excl_report_union.txt ]] && echo "union with exclusions: $OUT/excl_report_union.txt"
echo "[$(date +%T)] done"
