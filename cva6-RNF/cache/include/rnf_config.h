 /*
 * Copyright (c) 2026 Tampere University
 * Licensed under the Solderpad Hardware License v 2.1, see LICENSE for details.
 * SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
 */

//==================================================================================================
//  Filename        : rnf_config
//  Author          : Teemu Rinne, Tampere University
//
//  Description     : Size configuration macros for AMBA CHI based RN-F coherent cache
//
//==================================================================================================


`ifndef RNF_CONFIGS
`define RNF_CONFIGS
`endif

`define RNF_CACHE_SIZE 32768    //262144 //131072 //65536 //32768(default)
`define RNF_WAY_COUNT 4
`define RNF_WAY_WIDTH 2 //$clog(`RNF_WAY_COUNT)
`define RNF_MSHR_COUNT 2

// RNF_WMT_EXTENDED_ALIAS is needed whenever one L1.5 way (64B lines) spans more
// address space than one L1D way (16B lines): 8KB vs 2KB already at 32KB/4-way.
`define RNF_WMT_EXTENDED_ALIAS

