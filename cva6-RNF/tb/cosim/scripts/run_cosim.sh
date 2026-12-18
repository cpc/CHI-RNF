#!/bin/bash
# Copyright (c) 2026 Customized Parallel Computing (CPC) Group, Tampere University
#
# SPDX-License-Identifier: Apache-2.0
#
# run_cosim.sh -- run one gem5 + Questa co-simulation of the CVA6 + RN-F
# system and print a verdict line.
#
# usage: run_cosim.sh <label> <test> [sim_ns] [wall_s]
#   <test>  firmware name; <BINDIR>/<test>.bin is loaded as gem5 DRAM image
#
# env:   GEM5_COSIM  gem5_co_simulation checkout (gem5 built, SC bridge built
#                    into this tree's work library)                 [required]
#        RNF         cva6-RNF directory holding work/      [this checkout's]
#        WORKLIB     Questa library holding the top    [<RNF>/work; <RNF>/work_dw<DW>
#                    for a 256/128-bit DAT build of build_cosim_tops.sh]
#        OPT         elaborated top in WORKLIB         [tb_chi_system_gem5_opt]
#        NRNF        RN-F count for gem5, must match the top's CORE_COUNT  [2]
#        BINDIR      directory of <test>.bin              [$GEM5_COSIM/sw/build]
#        OUTROOT     results root                       [$PWD/cosim-runs]
#        PRE_DO      Questa commands before 'run', e.g. "coverage save -onexit cosim.ucdb; "
#        VSIM_ARGS   extra vsim options, e.g. -coverage
#        QUESTA      Questa install (bin/vsim); else vsim from PATH
#        LIBSTDCXX   libstdc++ preloaded into vsim (SystemC bridge needs the
#                    system one, not Questa's)  [/usr/lib/x86_64-linux-gnu/libstdc++.so.6]
#
# Results in <OUTROOT>/<label>/<test>/: gem5.log, vsim.log, trace_hart_<N>.log
# (CVA6 commit traces; times printed as "ns" are really ps).
#
# The verdict comes from the CVA6 commit trace (value stored to tohost /
# fromhost), not from gem5, which only sees which line was touched:
#   PASS            tohost  (0x80040000) = 1
#   FAIL(line N)    fromhost (0x80040040) = 0xFA11..N  (cosim_fail(__LINE__))
#   TIMEOUT / HANG  no verdict within wall_s / sim_ns
HERE="$(cd "$(dirname "$0")" && pwd)"
LABEL=$1; TEST=$2; SIM_NS=${3:-3000000}; WALL=${4:-600}
[[ -n "$LABEL" && -n "$TEST" ]] || { sed -n 2,32p "$0"; exit 2; }
: "${GEM5_COSIM:?set GEM5_COSIM to the gem5_co_simulation checkout}"
G5=$GEM5_COSIM
RNF=${RNF:-$(cd "$HERE/../../.." && pwd)}
WORKLIB=${WORKLIB:-$RNF/work}
OPT=${OPT:-tb_chi_system_gem5_opt}; NRNF=${NRNF:-2}
BINDIR=${BINDIR:-$G5/sw/build}
OUTROOT=${OUTROOT:-$PWD/cosim-runs}
LIBSTDCXX=${LIBSTDCXX:-/usr/lib/x86_64-linux-gnu/libstdc++.so.6}
OUT=$OUTROOT/$LABEL/$TEST; rm -rf "$OUT"; mkdir -p "$OUT"
[[ -n "${QUESTA:-}" ]] && export PATH="$QUESTA/bin:$PATH"
export MTI_VCO_MODE=${MTI_VCO_MODE:-64}   # else sccom/vsim may pick the 32-bit kernel

cp "$BINDIR/$TEST.bin" "$G5/chi_vip/dram_fw.bin" || exit 1
rm -f /dev/shm/chi_vip_0

( cd "$G5" && exec timeout $((WALL+60)) gem5/build/X86_CHI/gem5.opt -d "$OUT/m5out" \
    config/chi/chi_hnf_only.py --num-rnf "$NRNF" --max-ticks 500000000000000 ) > "$OUT/gem5.log" 2>&1 &
G5PID=$!
for i in $(seq 60); do grep -q "created shm" "$OUT/gem5.log" 2>/dev/null && break; sleep 0.5; done

T0=$(date +%s)
( cd "$OUT" && LD_PRELOAD=$LIBSTDCXX timeout "$WALL" \
    vsim -c -t 10ps ${VSIM_ARGS:-} -lib "$WORKLIB" "$OPT" -l "$OUT/vsim.log" \
    -do "${PRE_DO:-}run ${SIM_NS}ns; quit -f" > /dev/null 2>&1 ); VRC=$?
T1=$(date +%s)
sleep 2; kill $G5PID 2>/dev/null; wait $G5PID 2>/dev/null
rm -f /dev/shm/chi_vip_0

st=$(grep -h -E 'PA: 0*80040(000|040)' "$OUT"/trace_hart_*.log 2>/dev/null | head -1)
pa=$(sed -n 's/.*PA: 0*\(80040[0-9a-f]*\).*/\1/p' <<<"$st")
val=$(sed -n 's/^.*\(sd\|sw\) *[a-z0-9]*,[^:]*: *\([0-9a-f]*\).*/\2/p' <<<"$st")
if   [[ $pa == 80040000 && $((16#${val:-0})) -eq 1 ]]; then V=PASS
elif [[ $pa == 80040040 ]]; then V="FAIL(line $((16#${val: -4})))"
elif [[ -n $pa ]]; then V="TOHOST=0x$val"
elif [[ $VRC == 124 ]]; then V=TIMEOUT
else V=HANG; fi
gem5=$(grep -o "Exited: '[^']*'" "$OUT/gem5.log" | head -1)
ops=$(grep -o 'makeReqMsg op=0x[0-9a-f]*' "$OUT/gem5.log" | sort | uniq -c | awk '{printf "%s:%s ", substr($3,4), $1}')
errs=$(grep -cE '^# \*\* (Error|Fatal)' "$OUT/vsim.log")
simt=$(grep -o 't= *[0-9.]* ns' "$OUT/vsim.log" | tail -1 | tr -d ' ')
printf "%-14s %-24s %-14s wall=%3ss vsimErr=%s last=%s gem5=%s\n    ops: %s\n" \
    "$LABEL" "$TEST" "$V" $((T1-T0)) "$errs" "$simt" "${gem5:-none}" "$ops"
