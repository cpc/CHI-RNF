#!/usr/bin/env bash
# Copyright (c) 2026 Customized Parallel Computing (CPC) Group, Tampere University
# Author: Abdesattar Kalache <abdesattar.kalache@tuni.fi>
#
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at:
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
# implied.  See the License for the specific language governing
# permissions and limitations under the License.
# run_all_rnf.sh -- batched sweep over the RN-F IP-level vectors.
#
# Splits vectors_rnf/*.txt into BATCH_SIZE-sized chunks, runs each
# chunk with PAR_JOBS parallel vsim invocations, prints per-batch +
# overall PASS/FAIL/HANG/TIMEOUT counts (HANG = L1.5 no-ack-timeout).
#
# Usage:
#   QUESTA=/path/to/questa ./run_all_rnf.sh
#   BATCH_SIZE=200 PAR_JOBS=8 ./run_all_rnf.sh
#   PATTERN='I__SW_enqueue_*' ./run_all_rnf.sh     # restrict by glob
#   DW=128 ./run_all_rnf.sh                         # CHI DAT width 128/256/512
#   EXTRA_PLUSARGS=+USE_TRIGGERS ./run_all_rnf.sh  # extra vsim plusargs

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
TB_DIR="$(cd "$HERE/.." && pwd)"
BUILD="$TB_DIR/questa_build"
VEC_DIR="${VEC_DIR:-$HERE/vectors_rnf}"
DW="${DW:-256}"                            # CHI DAT width (rnf_ip_tb CHIE_DATA_WIDTH_PARAM)
DW_SRC_DEFAULT=256                         # its default in rnf_ip_tb.sv
# Logs (and the merged UCDB named after them) are kept per width; the
# default width keeps the historical names.
if [[ "$DW" == "$DW_SRC_DEFAULT" ]]; then
    LOG_DIR="${LOG_DIR:-$HERE/run_all_rnf_logs}"
else
    LOG_DIR="${LOG_DIR:-$HERE/run_all_rnf_dw${DW}_logs}"
fi

QUESTA="${QUESTA:-${QUESTA_HOME:-}}"
# Questa tool: $QUESTA/bin/<tool>, else $QUESTA/<tool> (QUESTA pointing at the
# linux_x86_64 dir), else <tool> on PATH.
qtool() {
    if [[ -n "$QUESTA" && -x "$QUESTA/bin/$1" ]]; then echo "$QUESTA/bin/$1"
    elif [[ -n "$QUESTA" && -x "$QUESTA/$1" ]]; then echo "$QUESTA/$1"
    elif command -v "$1" >/dev/null 2>&1; then command -v "$1"
    else echo "[run_all_rnf] cannot find '$1': set QUESTA or put Questa on PATH" >&2; exit 2
    fi
}
VSIM="$(qtool vsim)"   || exit 2
VOPT="$(qtool vopt)"   || exit 2
VCOVER="$(qtool vcover)" || exit 2
BATCH_SIZE="${BATCH_SIZE:-100}"
PAR_JOBS="${PAR_JOBS:-4}"
PER_VEC_TIMEOUT="${PER_VEC_TIMEOUT:-30}"   # seconds
PATTERN="${PATTERN:-*.txt}"
COVERAGE="${COVERAGE:-0}"                  # 1 = emit per-vector .ucdb
# Extra vsim plusargs, e.g. +USE_TRIGGERS: each vector event waits for
# its @trig{} precondition (tx_phase / tx_op) and SW ops are dispatched
# without blocking, so a snoop can land while a load / atomic / NC write
# is still outstanding.  Without it those race bins stay at zero.
EXTRA_PLUSARGS="${EXTRA_PLUSARGS:-}"
MERGED_UCDB="${MERGED_UCDB:-$(dirname "$LOG_DIR")/$(basename "$LOG_DIR" _logs)_cov_merged.ucdb}"

# ── Sanity ───────────────────────────────────────────────────────────
case "$DW" in
    128|256|512) ;;
    *) echo "[run_all_rnf] unsupported DW='$DW' (use 128, 256 or 512)" >&2; exit 2 ;;
esac
if [[ ! -d "$VEC_DIR" ]]; then
    echo "[run_all_rnf] no vectors at $VEC_DIR — run gen_from_rnf.py first" >&2
    exit 2
fi
if [[ ! -d "$BUILD" ]]; then
    echo "[run_all_rnf] build dir not found; running 'make rnf-ip-compile' first..."
    (cd "$TB_DIR" && QUESTA="$QUESTA" make rnf-ip-compile) || exit $?
fi

rm -rf "$LOG_DIR"
mkdir -p "$LOG_DIR"

# Pre-vopt once (with +cover when COVERAGE=1) into a named opt'd
# top so parallel vsims all share the same instrumented design and
# don't race on work/_lock.  Without this, COVERAGE=1 + -novopt
# yields empty UCDBs (no instrumentation), and dropping -novopt
# triggers a vopt race across the parallel vsim invocations.
# One opt'd top per CHI DAT width (vopt -G), so sweeps at different
# widths do not overwrite each other's design.
OPT_TOP="rnf_ip_tb_opt_dw$DW"
(
    cd "$BUILD" || exit 1
    dw_g="-G/rnf_ip_tb/CHIE_DATA_WIDTH_PARAM=$DW"
    if [[ "$COVERAGE" == "1" ]]; then
        echo "[run_all_rnf] pre-vopt with coverage (DW=$DW) ..."
        "$VOPT" +acc +cover=bcestf $dw_g -o "$OPT_TOP" work.rnf_ip_tb \
            > vopt.log 2>&1 || { echo "[run_all_rnf] vopt failed (see $BUILD/vopt.log)"; exit 1; }
    else
        echo "[run_all_rnf] pre-vopt (DW=$DW) ..."
        "$VOPT" +acc $dw_g -o "$OPT_TOP" work.rnf_ip_tb \
            > vopt.log 2>&1 || { echo "[run_all_rnf] vopt failed (see $BUILD/vopt.log)"; exit 1; }
    fi
    # vopt only warns (vopt-3040) about an unknown -G parameter and builds
    # the source default: fatal for any width other than that default.
    if grep -q 'vopt-3040' vopt.log && [[ "$DW" != "$DW_SRC_DEFAULT" ]]; then
        echo "[run_all_rnf] rnf_ip_tb has no CHIE_DATA_WIDTH_PARAM parameter, so DW=$DW cannot be set" >&2
        exit 1
    fi
) || exit $?

mapfile -t VECTORS < <(find "$VEC_DIR" -maxdepth 1 -name "$PATTERN" | sort)
N=${#VECTORS[@]}
if (( N == 0 )); then
    echo "[run_all_rnf] no vectors matched pattern '$PATTERN'" >&2
    exit 2
fi

echo "[run_all_rnf] $N vector(s), DW=$DW, batch=$BATCH_SIZE, parallel=$PAR_JOBS, timeout=${PER_VEC_TIMEOUT}s${EXTRA_PLUSARGS:+, plusargs=$EXTRA_PLUSARGS}"
echo "[run_all_rnf] logs -> $LOG_DIR/"

# ── Per-vector runner (called by xargs -P) ────────────────────────────
run_one() {
    local vec="$1"
    local base
    base=$(basename "$vec" .txt)
    local log="$LOG_DIR/$base.log"
    local result_file="$LOG_DIR/$base.result"
    local ucdb_file="$LOG_DIR/$base.ucdb"

    local cov_arg=""
    local cov_save=""
    if [[ "$COVERAGE" == "1" ]]; then
        cov_arg="-coverage -onfinish stop"
        cov_save="coverage save $ucdb_file;"
    fi

    cd "$BUILD" >/dev/null || return 1
    # Point at the pre-vopt'd top (built once above) so parallel
    # vsims don't each kick off vopt and race on work/_lock.
    timeout --kill-after=2s "$PER_VEC_TIMEOUT"s \
        "$VSIM" -c -t 10ps -suppress 3009 -suppress 12110 \
            $cov_arg "work.$OPT_TOP" \
            +VECTOR="$vec" $EXTRA_PLUSARGS \
            -do "run -all; $cov_save quit -f;" \
            > "$log" 2>&1
    local rc=$?

    if [[ $rc -eq 124 ]]; then
        echo "TIMEOUT" > "$result_file"
    elif grep -q 'SNP_MON.*violation' "$log"; then
        echo "FAIL" > "$result_file"     # snoop-hazard monitor tripped
    elif grep -q '\[MEM_ORACLE\]' "$log"; then
        # Data-freshness oracle mismatch.  Match the bracketed tag only:
        # the bare word also appears in the benign
        # "[WV_PROBE] END: LD-back hit; MEM_ORACLE check delivered".
        echo "FAIL" > "$result_file"
    elif grep -qE '^# \*\* (Error|Fatal)' "$log"; then
        echo "FAIL" > "$result_file"     # any other $error/$fatal (HNF FIFO overflow, watchdog, ...)
    elif grep -q 'no-ack-timeout' "$log"; then
        # The L1.5 stopped accepting core requests (a $display, not an
        # $error, so the checks above miss it).  The replay still prints
        # "done:", so without this a wedged RN-F was counted as PASS.
        echo "HANG" > "$result_file"
    elif grep -q '\[REPLAY\] === .* done:' "$log"; then
        echo "PASS" > "$result_file"
    else
        echo "FAIL" > "$result_file"
    fi
}
export -f run_one
export BUILD LOG_DIR PER_VEC_TIMEOUT COVERAGE VSIM OPT_TOP EXTRA_PLUSARGS

# ── Batch loop ───────────────────────────────────────────────────────
total_pass=0; total_fail=0; total_timeout=0; total_hang=0
batch_idx=0

for (( i = 0; i < N; i += BATCH_SIZE )); do
    batch_idx=$((batch_idx + 1))
    end=$(( i + BATCH_SIZE ))
    (( end > N )) && end=$N
    batch=("${VECTORS[@]:$i:$((end - i))}")
    t0=$(date +%s)
    echo "[batch $batch_idx] vectors $((i+1))..$end (size ${#batch[@]})"

    printf '%s\n' "${batch[@]}" | \
        xargs -n1 -P "$PAR_JOBS" -I{} bash -c 'run_one "$@"' _ {}

    # Tally batch
    bp=0; bf=0; bt=0; bh=0
    for vec in "${batch[@]}"; do
        base=$(basename "$vec" .txt)
        r=$(cat "$LOG_DIR/$base.result" 2>/dev/null)
        case "$r" in
            PASS)    bp=$((bp+1));;
            FAIL)    bf=$((bf+1));;
            TIMEOUT) bt=$((bt+1));;
            HANG)    bh=$((bh+1));;
            *)       bf=$((bf+1));;
        esac
    done
    total_pass=$((total_pass + bp))
    total_fail=$((total_fail + bf))
    total_timeout=$((total_timeout + bt))
    total_hang=$((total_hang + bh))
    t1=$(date +%s)
    echo "[batch $batch_idx] PASS=$bp FAIL=$bf HANG=$bh TIMEOUT=$bt  (elapsed $((t1 - t0))s)"
done

echo
echo "[run_all_rnf] DONE"
echo "  total    $N"
echo "  PASS     $total_pass"
echo "  FAIL     $total_fail"
echo "  HANG     $total_hang"
echo "  TIMEOUT  $total_timeout"

# ── Merge per-vector UCDBs into one + summary report ────────────────
if [[ "$COVERAGE" == "1" ]]; then
    echo
    echo "[run_all_rnf] merging UCDBs..."
    ucdbs=("$LOG_DIR"/*.ucdb)
    if (( ${#ucdbs[@]} == 0 )); then
        echo "[run_all_rnf] no .ucdb files emitted -- coverage not collected"
    else
        (cd "$BUILD" && \
         "$VCOVER" merge -out "$MERGED_UCDB" "${ucdbs[@]}" >/dev/null 2>&1) \
            && echo "[run_all_rnf] merged -> $MERGED_UCDB" \
            || echo "[run_all_rnf] merge failed"
        echo
        (cd "$BUILD" && "$VCOVER" report -summary "$MERGED_UCDB" 2>/dev/null)
    fi
fi
