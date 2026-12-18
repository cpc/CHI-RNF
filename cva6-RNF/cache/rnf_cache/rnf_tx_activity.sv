/*
 * Copyright (c) 2026 Tampere University
 * Licensed under the Solderpad Hardware License v 2.1, see LICENSE for details.
 * SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
 */

//==================================================================================================
//  Filename        : rnf_tx_activity
//  Author          : Teemu Rinne, Tampere University
//
//  Description     : Protocol-layer activity of the RN-F.  tx_link_busy is high while the RN-F
//                    has transactions or snoops in progress.  It
//                      - keeps the TX link (TXLINKACTIVEREQ) in Run, or activates it, whatever the
//                        tx_link_enable input says: CHI-E 14.5 recommends entering TX DEACTIVATE
//                        only with no protocol flits left to send
//                      - drives TXSACTIVE (CHI-E 14.7)
//
//                    Busy while any of these holds:
//                      - a request waits for TXREQ (txreq_encoder) or a WriteBack is being issued
//                      - rx_control is busy: the request register holds a request (sent, not
//                        completed), a response/snoop is being handled or an inbound RSP/DAT/SNP
//                        flit is buffered
//                      - the TXDAT link buffer still holds a line
//                      - a snoop has been received and its SnpResp/SnpRespData has not been sent:
//                        the snoop leaves rx_control for the L1.5 pipeline, so it is tracked here,
//                        from RXSNP to the response flit
//                    tx_link_busy drops only after IDLE_HOLD idle cycles, to cover the handoffs
//                    between the stages above.
//
//==================================================================================================

`include "rnf_param.v"
`include "rnf_defines.v"
`include "chie_defines.v"

module rnf_tx_activity `RNF_PARAM (
   input wire                                         clk,
   input wire                                         rst_n,

   input wire                                         rxctrl_busy,
   input wire                                         txreq_pending,
   input wire                                         writeback_pending,
   input wire                                         txdat_busy,

   input wire                                         rxsnp_valid,      // snoop received (not SnpLCrdReturn)
   input wire                                         txrspflitv,
   input wire [`CHIE_RSP_FLIT_OPCODE_WIDTH-1:0]       txrsp_opcode,
   input wire                                         txdatflitv,
   input wire [`CHIE_DAT_FLIT_OPCODE_WIDTH-1:0]       txdat_opcode,
   input wire [`CHIE_DAT_FLIT_DATAID_WIDTH-1:0]       txdat_dataid,

   output wire                                        tx_link_busy
);

localparam int IDLE_HOLD = 4;
localparam int SNP_CNT_W = 5;
// Snoop data is always sent as a full line: its last beat
localparam [`CHIE_DAT_FLIT_DATAID_WIDTH-1:0] LAST_DATAID = (CHIE_DATA_WIDTH_PARAM == 512) ? 2'd0 :
                                                           (CHIE_DATA_WIDTH_PARAM == 256) ? 2'd2 : 2'd3;

reg [SNP_CNT_W-1:0]           snp_cnt;
reg [$clog2(IDLE_HOLD+1)-1:0] hold_cnt;

wire snp_resp_sent = (txrspflitv && (txrsp_opcode == `CHIE_SNPRESP || txrsp_opcode == `CHIE_SNPRESPFWDED)) ||
                     (txdatflitv && txdat_dataid == LAST_DATAID &&
                      (txdat_opcode == `CHIE_SNPRESPDATA || txdat_opcode == `CHIE_SNPRESPDATAPTL ||
                       txdat_opcode == `CHIE_SNPRESPDATAFWDED));

wire busy_now = rxctrl_busy || txreq_pending || writeback_pending || txdat_busy ||
                rxsnp_valid || (snp_cnt != 'd0);

always @ (posedge clk) begin
   if (~rst_n) begin
      snp_cnt  <= 'b0;
      hold_cnt <= 'b0;
   end else begin
      snp_cnt  <= snp_cnt + rxsnp_valid - snp_resp_sent;
      hold_cnt <= (busy_now) ? IDLE_HOLD : (hold_cnt != 'd0) ? hold_cnt - 1'b1 : hold_cnt;
   end
end

assign tx_link_busy = busy_now || (hold_cnt != 'd0);

`ifndef SYNTHESIS
always @ (posedge clk)
   if (rst_n) begin
      if (snp_resp_sent && !rxsnp_valid && snp_cnt == 'd0)
         $error("%m: snoop response sent with no snoop outstanding");
      if (rxsnp_valid && !snp_resp_sent && &snp_cnt)
         $error("%m: outstanding-snoop counter overflow");
   end
`endif

endmodule
