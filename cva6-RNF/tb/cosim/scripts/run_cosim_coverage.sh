#!/bin/bash
# Copyright (c) 2026 Customized Parallel Computing (CPC) Group, Tampere University
#
# SPDX-License-Identifier: Apache-2.0
#
# run_cosim_coverage.sh -- system-level RN-F code coverage for one core count.
#
# usage: run_cosim_coverage.sh <cores> <bindir> [test ...]
#   Runs every <bindir>/*.bin (or the named tests) on tb_chi_system_gem5_cov_c<cores>
#   (build_cosim_tops.sh, COVERAGE=1), saves one UCDB per run, merges them and
#   writes the item-level report excl_report.py takes:
#     <OUTROOT>/cov-c<cores>/<test>/cosim.ucdb    per run
#     <OUTROOT>/cov-c<cores>/merged.ucdb
#     <OUTROOT>/cov-c<cores>/details.txt
#     <OUTROOT>/cov-c<cores>/verdicts.txt         one run_cosim.sh line per test
#
# env: as run_cosim.sh (GEM5_COSIM, QUESTA, OUTROOT, ...), plus
#      SIM_NS [8000000]  WALL [1500]  per run.
#
# Software for the paper comparison (in $GEM5_COSIM/sw, see README.md):
#   make RV_PREFIX=<riscv64-unknown-elf-> HARTS=<cores> DS_N=16 ds app
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
(( $# >= 2 )) || { sed -n 2,22p "$0"; exit 2; }
N=$1; BIN=$2; shift 2
OUTROOT=${OUTROOT:-$PWD/cosim-runs}; export OUTROOT
[[ -n "${QUESTA:-}" ]] && export PATH="$QUESTA/bin:$PATH"
export MTI_VCO_MODE=${MTI_VCO_MODE:-64}
LABEL=cov-c$N; D=$OUTROOT/$LABEL
TESTS=("$@"); (( ${#TESTS[@]} )) || mapfile -t TESTS < <(ls "$BIN" | sed -n 's/\.bin$//p')
mkdir -p "$D"; : > "$D/verdicts.txt"
for t in "${TESTS[@]}"; do
    OPT=tb_chi_system_gem5_cov_c$N NRNF=$N BINDIR=$BIN VSIM_ARGS=-coverage \
    PRE_DO="coverage save -onexit cosim.ucdb; " \
        "$HERE/run_cosim.sh" "$LABEL" "$t" "${SIM_NS:-8000000}" "${WALL:-1500}" | tee -a "$D/verdicts.txt"
done
# vcover warns (vcover-6854) about the identical test names; the data still merges.
vcover merge -out "$D/merged.ucdb" "$D"/*/cosim.ucdb > "$D/merge.log" 2>&1
vcover report -details -all -multibitverbose -code bcestf "$D/merged.ucdb" > "$D/details.txt" 2>/dev/null
echo "[cosim-cov] $(grep -c PASS "$D/verdicts.txt")/${#TESTS[@]} PASS; details in $D/details.txt"
