#!/bin/bash
# Copyright (c) 2026 Customized Parallel Computing (CPC) Group, Tampere University
#
# SPDX-License-Identifier: Apache-2.0
#
# build_cosim_tops.sh -- build the gem5 co-simulation tops in cva6-RNF/work
# (CHI DAT width 512) or cva6-RNF/work_dw<DW> (DW=256 or 128).
#
#   1. SystemC bridge (gem5 side, questa_top_ipc_wrap) into the library,
#      built with CHI_DW=<DW>                                         [BRIDGE=1]
#   2. vlog of the RN-F + CVA6 + cosim testbench (tb/chi_flist + riscv_rnf_gem5_tb.sv)
#   3. vopt per core count N in CORES:
#        tb_chi_system_gem5_opt        N = 2 (the default top run_cosim.sh uses)
#        tb_chi_system_gem5_c<N>       every N in CORES
#        tb_chi_system_gem5_cov_c<N>   with COVERAGE=1: +cover=bcestf on the
#                                      RN-F, CVA6 (ariane_verilog_wrap) excluded
#
# env: QUESTA      Questa install (bin/vlog, bin/sccom)                [required]
#      GEM5_COSIM  gem5_co_simulation checkout       [required if BRIDGE=1]
#      LIBSOC      SystemC-Components (SCC) install  [required if BRIDGE=1]
#      CORES       core counts to elaborate                         ["1 2 4"]
#      COVERAGE    1 = also the coverage tops                            [1]
#      BRIDGE      1 = (re)build the SystemC bridge                      [1]
#      DW          RTL CHI DAT width, CHIE_DATA_WIDTH_PARAM: 512, 256, 128 [512]
#
# Notes:
#  * The core count MUST be overridden as -GCORE_COUNT=N; the hierarchical
#    form (-G tb_chi_system.CORE_COUNT=N) is silently ignored by vopt.
#  * The bridge's CHI_DW MUST equal the RTL DAT width (the gem5 Makefile
#    defaults to 256): it sets the link credits per line and the spacing of
#    the line flits it sends.  A mismatch hangs at boot (dropped CompData).
#    Each width therefore gets its own library; run it with
#    WORKLIB=<RNF>/work_dw<DW> run_cosim.sh ...
#  * MTI_VCO_MODE=64, or sccom uses the 32-bit gcc.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
RNF="$(cd "$HERE/../../.." && pwd)"                 # cva6-RNF
export PROJ_ROOT="$(cd "$RNF/.." && pwd)"           # repo root, used by tb/chi_flist
: "${QUESTA:?set QUESTA to the Questa install (directory holding bin/)}"
export PATH="$QUESTA/bin:$PATH" MTI_VCO_MODE=64
CORES="${CORES:-1 2 4}"; COVERAGE="${COVERAGE:-1}"; BRIDGE="${BRIDGE:-1}"; DW="${DW:-512}"
case "$DW" in 512) LIB=work ;; 256|128) LIB=work_dw$DW ;;
    *) echo "DW must be 512, 256 or 128"; exit 2 ;; esac
LOG="$RNF/work_build_logs"; [[ $DW == 512 ]] || LOG="${LOG}_dw$DW"; mkdir -p "$LOG"
cd "$RNF" || exit 1
[[ -d $LIB ]] || vlib $LIB

if [[ "$BRIDGE" == 1 ]]; then
    : "${GEM5_COSIM:?set GEM5_COSIM (needed for the SystemC bridge)}"
    : "${LIBSOC:?set LIBSOC to the SCC install (needed for the SystemC bridge)}"
    echo "[build] SystemC bridge (CHI_DW=$DW) into $LIB"
    make -C "$GEM5_COSIM/chi_vip" rnf_build_sc QUESTA="$QUESTA" LIBSOC="$LIBSOC" \
        CHI_DW="$DW" RNF_WORK="$RNF/$LIB" > "$LOG/bridge.log" 2>&1 \
        || { echo "bridge build failed, see $LOG/bridge.log"; exit 1; }
    # its SV wrapper module, instantiated by riscv_rnf_gem5_tb.sv
    vlog -sv -work $LIB "$GEM5_COSIM/chi_vip/questa/questa_top_ipc_wrap.sv" > "$LOG/vlog_wrap.log" 2>&1 \
        || { echo "wrapper vlog failed, see $LOG/vlog_wrap.log"; exit 1; }
fi

echo "[build] vlog"
# RNF_NO_ORDERED_IO: the gem5 (slicc) HN-F sends no ReadReceipt, so the RN-F
# must not issue Device/ordered IO requests (txreq_encoder.v).
vlog -sv -work $LIB -mfcu -suppress 2583 -suppress 3009 -suppress 2650 \
    +define+RNF_NO_ORDERED_IO \
    -f tb/chi_flist tb/cosim/riscv_rnf_gem5_tb.sv > "$LOG/vlog.log" 2>&1 \
    || { echo "vlog failed, see $LOG/vlog.log"; exit 1; }

opt() {   # opt <name> <vopt args...>
    local name=$1; shift
    vopt -work $LIB +acc -GCHIE_DATA_WIDTH_PARAM="$DW" "$@" tb_chi_system -o "$name" > "$LOG/vopt_$name.log" 2>&1 \
        || { echo "vopt $name failed, see $LOG/vopt_$name.log"; exit 1; }
    echo "[build] $name"
}
opt tb_chi_system_gem5_opt -GCORE_COUNT=2
for n in $CORES; do
    opt "tb_chi_system_gem5_c$n" -GCORE_COUNT="$n"
    [[ "$COVERAGE" == 1 ]] && opt "tb_chi_system_gem5_cov_c$n" -GCORE_COUNT="$n" \
        +cover=bcestf +nocover=bcestf+ariane_verilog_wrap.
done
echo "[build] done (logs in $LOG)"
