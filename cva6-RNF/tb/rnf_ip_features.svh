// Copyright (c) 2026 Customized Parallel Computing (CPC) Group, Tampere University
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// rnf_ip_features.svh -- which RN-F RTL features the IP-level testbench
// may exercise.  The testbench, unit tests and covergroups read their
// RTL-dependent choices from this file only.
//
// This RTL:
//   * the core-side interface is the OpenPiton one: store data is taken
//     big-endian (swendian64) and load data is returned on four 64-bit
//     big-endian words l15_transducer_data_0..3;
//   * a store to an SC line upgrades with ReadUnique (CleanUnique is
//     commented out in txreq_encoder.v), and the L1.5 issues no
//     ReadNoSnp for non-cacheable loads;
//   * no RetryAck / PCrdGrant handling, no CHI exclusives;
//   * inbound snoops: SnpUnique, SnpCleanInvalid, SnpShared, SnpClean,
//     SnpCleanShared, SnpMakeInvalid only.
// Any switch can also be set from the command line (+define+...).

`ifndef RNF_IP_FEATURES_SVH
`define RNF_IP_FEATURES_SVH

// Core-side interface of rnf_cache_wrap (see above).
`define RNF_TB_LEGACY_CORE_IF

// RN-F RTL features (undefined = not in this RTL; dependent unit tests
// report SKIP, covergroups ignore the bins, the Murphi model does not
// generate the stimulus -- see testgen/murphi_rnf/rnf_fsm.m).
// `define RNF_TB_HAS_CLEANUNIQUE   // store to SC -> CleanUnique
// `define RNF_TB_HAS_RETRYACK      // RetryAck / PCrdGrant
// `define RNF_TB_HAS_READNOSNP     // non-cacheable loads -> ReadNoSnp
// `define RNF_TB_HAS_EXT_SNOOPS    // SnpOnce, SnpNotSharedDirty, SnpQuery,
//                                  // SnpPreferUnique, Snp*Stash
// `define RNF_TB_HAS_FWD_SNOOPS    // Snp*Fwd + DCT
// `define RNF_TB_HAS_EXCLUSIVE     // CHI exclusives for LR/SC

// Widest core-side return line, unless an L1.5 header already defines it.
`ifndef L1_MAX_LINE_WIDTH
`define L1_MAX_LINE_WIDTH 256
`endif

`endif
