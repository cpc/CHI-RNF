# Copyright (c) 2026 Customized Parallel Computing (CPC) Group, Tampere University
#
# SPDX-License-Identifier: Apache-2.0
#
# FSM coverage exclusions for the RN-F IP-level runs (rnf_ip_tb).
#
# Apply to a merged UCDB:
#     vsim -c -viewcov <ucdb> -do "do coverage_exclude_rnf_fsm.do; coverage save <ucdb>; quit -f"
#
# Scoped by instance and FSM variable, not by line number, so RTL edits
# elsewhere do not invalidate it.  Questa names the states of
# fetch_state_s1 by order of appearance (stN), not by value; the map below
# was read from `vcover report -code f -details` on 2026-11-20.  If states
# are added to or reordered in rnf_pipeline.v, re-read it and update.
# Excluding a state also excludes every transition into or out of it.
#
# ── rnf_pipeline fetch_state_s1: unreachable with 512-bit L1D lines ──────
# CONFIG_L1D_CACHELINE_WIDTH is 512 (cache/include/l15.tmp.h), so every
# line-granular operation takes a single pass and the multi-pass states
# used for 128/256-bit L1D lines are never entered (each next-state
# assignment selects them only when the width is 128 or 256):
#   st10/st11/st12  value 2/3/4    INVAL_2 / INVAL_3 / INVAL_4      (PCX flush, AMO)
#   st4/st5/st6     value 10/11/12 CPX_INVAL_2 / _3 / _4             (NOC2 data invalidation)
#   st7/st8/st9     value 13/14/15 EVICT_2 / EVICT_3 / EVICT_4       (NOC2 ack-data eviction)
# The IP testbench has no instruction cache, so a NOC2 instruction
# invalidation never occurs:
#   st2             value 6        ICACHE_INVAL_2
# Kept (all hit): st0 NORMAL, st1 NOC2_WRITEBACK_DONE (5), st3 PCX_WRITEBACK_DONE (1).
# Revisit this block for a 128- or 256-bit L1D build.
# master RTL (the NorCAS'26 version) has 128-bit L1D lines
# (CONFIG_L1D_CACHELINE_WIDTH 128): do NOT apply this block there -- the
# multi-pass states are reachable and belong in the coverage figure.
coverage exclude -scope /rnf_ip_tb/u_dut/rnf_cache/pipeline -fstate fetch_state_s1 \
    st2 st4 st5 st6 st7 st8 st9 st10 st11 st12
