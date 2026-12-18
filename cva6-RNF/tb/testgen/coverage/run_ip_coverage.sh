#!/usr/bin/env bash
# Copyright (c) 2026 Customized Parallel Computing (CPC) Group, Tampere University
#
# SPDX-License-Identifier: Apache-2.0
#
# run_ip_coverage.sh -- IP-level RN-F coverage (see README.md section 1):
# Murphi-vector sweep with +USE_TRIGGERS + the
# directed unit tests at CHI data widths 128/256/512, merged, FSM exclusion
# for the 16 B L1D build applied, then
#   <OUT>/ip_merged.ucdb          sweep + unit tests
#   <OUT>/ip_merged_excl.ucdb     ... with the FSM exclusion
#   <OUT>/ip_sweeponly.ucdb       sweep alone
#   <OUT>/ip_cvg.txt              functional (covergroup) report
#   <OUT>/ip_code_excl.txt        code coverage, instance /rnf_ip_tb/u_dut, recursive
#   <OUT>/ip_modules.csv, ip_blocks.csv   per design unit / per block
#   <OUT>/ip_details.txt          item-level report, input to excl_report.py
#
# Env:
#   QUESTA     Questa install: the directory holding bin/ (or the linux_x86_64
#              dir itself)                                       [required]
#   PAR_JOBS   parallel vsims                                    [nproc - 2]
#   OUT        output directory                       [<this dir>/out_ip]
#   VECSET     full:       ../vectors_rnf, 8,375 vectors (gen_from_rnf.py)
#              compressed: ../vectors_rnf_prefix_shared, 218 hub vectors
#                          (gen_from_rnf_prefix_shared.py), same 222 bins  [full]
#              The set is generated if absent (needs rumur).
#   VEC_DIR    vector directory, overrides the one VECSET picks
#   PATTERN, PER_VEC_TIMEOUT   passed on to run_all_rnf.sh
#              [full: *.txt, 30 s; compressed: hub_*.txt, 900 s]
#   STEPS      subset of "compile vectors sweep unit report"     [all]
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
TG="$(cd "$HERE/.." && pwd)"
TB="$(cd "$TG/.." && pwd)"
RNF="$(cd "$TB/.." && pwd)"
: "${QUESTA:?set QUESTA to the Questa install (directory holding bin/)}"
if [[ -x "$QUESTA/bin/vsim" ]]; then QBIN="$QUESTA/bin"; else QBIN="$QUESTA"; fi
export PATH="$QBIN:$PATH" QUESTA
export MTI_VCO_MODE="${MTI_VCO_MODE:-64}"   # else bin/vsim may start the 32-bit kernel
PAR_JOBS="${PAR_JOBS:-$(( $(nproc) > 3 ? $(nproc) - 2 : 1 ))}"
OUT="${OUT:-$HERE/out_ip}"; mkdir -p "$OUT"
VECSET="${VECSET:-full}"
case "$VECSET" in
    full)       GEN=gen_from_rnf.py;               DEF_DIR=$TG/vectors_rnf
                export PATTERN="${PATTERN:-*.txt}" PER_VEC_TIMEOUT="${PER_VEC_TIMEOUT:-30}" ;;
    compressed) GEN=gen_from_rnf_prefix_shared.py; DEF_DIR=$TG/vectors_rnf_prefix_shared
                export PATTERN="${PATTERN:-hub_*.txt}" PER_VEC_TIMEOUT="${PER_VEC_TIMEOUT:-900}" ;;
    *) echo "VECSET must be full or compressed, not '$VECSET'" >&2; exit 2 ;;
esac
VEC_DIR="${VEC_DIR:-$DEF_DIR}"
STEPS="${STEPS:-compile vectors sweep unit report}"
EXCL="$TG/coverage_exclude_rnf_fsm_l1d128.do"
has() { [[ " $STEPS " == *" $1 "* ]]; }
log() { echo "[ip-cov] $* ($(date +%T))"; }

if has compile; then
    log "compile (COVERAGE=1)"
    (cd "$TB" && make rnf-ip-compile COVERAGE=1 VLOG_COV=) > "$OUT/compile.log" 2>&1 \
        || { echo "compile failed, see $OUT/compile.log"; exit 1; }
fi
if has vectors && [[ ! -d "$VEC_DIR" ]]; then
    log "generate $VECSET vector set -> $VEC_DIR"
    (cd "$TG" && python3 "$GEN" --vectors --outdir "$VEC_DIR") > "$OUT/vectors.log" 2>&1 \
        || { echo "vector generation failed (rumur on PATH?), see $OUT/vectors.log"; exit 1; }
fi
SWEEP_LOGS="$OUT/sweep_logs"
SWEEP_UCDB="$OUT/sweep_cov_merged.ucdb"
if has sweep; then
    log "sweep $VECSET set: $(find "$VEC_DIR" -maxdepth 1 -name "$PATTERN" ! -name manifest.txt | wc -l) vectors, $PAR_JOBS jobs"
    (cd "$TG" && COVERAGE=1 PAR_JOBS="$PAR_JOBS" EXTRA_PLUSARGS=+USE_TRIGGERS \
        VEC_DIR="$VEC_DIR" LOG_DIR="$SWEEP_LOGS" MERGED_UCDB="$SWEEP_UCDB" \
        ./run_all_rnf.sh) > "$OUT/sweep.log" 2>&1
    grep -E "PASS|FAIL|HANG|TIMEOUT" "$OUT/sweep.log" | tail -4
fi
UNIT_UCDB="$TB/questa_build/unit_cov/rnf_ip_unit_all.ucdb"
if has unit; then
    log "unit tests, DW 128/256/512"
    (cd "$RNF" && ./run_rnf_ip_unittests.sh -c -j "$PAR_JOBS" -D "128 256 512") > "$OUT/unit.log" 2>&1
    grep -E "PASS [0-9]+" "$OUT/unit.log" | tail -1
fi
if has report; then
    log "merge + reports"
    cd "$OUT" || exit 1
    cp "$SWEEP_UCDB" ip_sweeponly.ucdb
    vcover merge -out ip_merged.ucdb "$SWEEP_UCDB" "$UNIT_UCDB" > merge.log 2>&1
    cp ip_merged.ucdb ip_merged_excl.ucdb
    vsim -c -viewcov ip_merged_excl.ucdb \
        -do "do $EXCL; coverage save ip_merged_excl.ucdb; quit -f" > excl.log 2>&1
    vcover report -details -cvg ip_merged.ucdb > ip_cvg.txt 2>/dev/null
    vcover report -details -cvg ip_sweeponly.ucdb > ip_sweeponly_cvg.txt 2>/dev/null
    vcover report -recursive -instance=/rnf_ip_tb/u_dut -code bcestf ip_merged_excl.ucdb > ip_code_excl.txt 2>/dev/null
    VCOVER=vcover bash "$HERE/cov_modules.sh" ip_merged_excl.ucdb ip > /dev/null 2>&1
    vcover report -details -all -multibitverbose -code bcestf ip_merged_excl.ucdb > ip_details.txt 2>/dev/null
    grep -h "TOTAL COVERGROUP COVERAGE" ip_cvg.txt | head -1
    grep -E "^ +(Statements|Branches|Conditions|Expressions|FSM)" ip_code_excl.txt
fi
log "done, results in $OUT"
