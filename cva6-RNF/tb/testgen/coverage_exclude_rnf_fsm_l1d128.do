# Copyright (c) 2026 Customized Parallel Computing (CPC) Group, Tampere University
#
# SPDX-License-Identifier: Apache-2.0
#
# FSM coverage exclusions for the RN-F IP-level runs built with a 128-bit
# (16 B) L1D line (make ... EXTRA_VLOG_DEFS=+define+L1_16BYTE_CLINE).
# Counterpart of coverage_exclude_rnf_fsm.do (512-bit L1D build).
#
# With 16 B L1D lines every multi-pass sub-block walk state of
# fetch_state_s1 is reachable (and hit on 2026-11-25: INVAL_2/3/4,
# CPX_INVAL_2/3/4, EVICT_2/3/4).  Only the instruction-cache invalidation
# stays unreachable, the IP testbench has no instruction cache.  State
# names are by order of appearance; map read from
# `vcover report -code f -details` on 2026-11-25 (128-bit build):
#   st2  value 6  ICACHE_INVAL_2
coverage exclude -scope /rnf_ip_tb/u_dut/rnf_cache/pipeline -fstate fetch_state_s1 st2
