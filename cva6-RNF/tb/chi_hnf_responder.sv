/*
 * Copyright (c) 2026 Customized Parallel Computing (CPC) Group, Tampere University
 * Author: Abdesattar Kalache <abdesattar.kalache@tuni.fi>
 *
 * SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
 *
 * Licensed under the Solderpad Hardware License v2.1 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at:
 *
 *     https://solderpad.org/licenses/SHL-2.1/
 *
 * Unless required by applicable law or agreed to in writing, any work
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
 * implied.  See the License for the specific language governing
 * permissions and limitations under the License.
 */
/*
 * chi_hnf_responder.sv
 *
 * Abstract CHI-E HN-F counterparty for IP-level RN-F testing.
 *
 * Replaces the full HN-F RTL + chi_icn_beh combo with a programmable
 * responder that:
 *   * Issues TXRSP credits every cycle, TXREQ credits up to 15 outstanding
 *     (holdable), TXDAT credits except during a datasend hold.
 *   * Watches DUT TXREQFLITV / TXRSPFLITV / TXDATFLITV traffic.
 *   * For each captured REQ, queues one of several CHI-legal response
 *     paths driven by a public API (set_next_response* below).
 *   * Can inject snoops on demand via inject_snoop(...).
 *
 * It is **not** a faithful HN-F.  It models only what the RN-F's link
 * layer needs to see to make forward progress.  Faithful HN-F coherence
 * is the gem5 SLICC env's job in the production co-sim flow; this
 * responder exists so we can drive Murphi-derived vectors through the
 * L1.5+rnf_link at Questa speed.
 *
 * Usage from the parent TB:
 *
 *   chi_hnf_responder #(.RNF_NID(0), .HNF_NID(2)) u_hnf (
 *       .clk, .rst_n, ... CHI signals ...
 *   );
 *   ...
 *   u_hnf.set_next_response_compdata_uc(img);   // before do_load(): pre-arm,
 *                                               // answers the next REQ that fits
 *   u_hnf.set_next_response_comp(1'b1);         // head arm: answers the oldest
 *                                               // queued REQ (when head_needs_directive)
 *   u_hnf.inject_snoop_clean(addr);             // any time; ordered per CHI-E.b 4.11.2
 *
 * Unit-test extras (the vector sweep does not use them):
 *   set_next_response_opts(resperr, beat_rev, sep)  RespErr, reversed
 *       CompData beats, RespSepData + DataSepResp in either order
 *   set_next_response_hold() + send_rsp_flit / send_dat_flit
 *       take a REQ without answering; the TB sends hand-built flits
 *   preload_line(line, 512-bit image)   full line image for memory
 *   try_inject_snoop(..., fwdnid, fwdtxnid)   forwarding snoops
 */

`include "rnf_param.v"
`include "rnf_defines.v"
`include "chie_defines.v"

module chi_hnf_responder `RNF_PARAM (
    input  logic clk,
    input  logic rst_n,

    // ── TX side from DUT ────────────────────────────────────────────
    input  logic                          TXREQFLITV,
    input  logic [`CHIE_REQ_FLIT_RANGE]   TXREQFLIT,
    input  logic                          TXREQFLITPEND,
    input  logic                          TXRSPFLITV,
    input  logic [`CHIE_RSP_FLIT_RANGE]   TXRSPFLIT,
    input  logic                          TXRSPFLITPEND,
    input  logic                          TXDATFLITV,
    input  logic [`CHIE_DAT_FLIT_RANGE]   TXDATFLIT,
    input  logic                          TXDATFLITPEND,

    // Credits we issue to DUT
    output logic                          TXREQLCRDV,
    output logic                          TXRSPLCRDV,
    output logic                          TXDATLCRDV,

    // ── RX side to DUT ──────────────────────────────────────────────
    output logic                          RXRSPFLITV,
    output logic [`CHIE_RSP_FLIT_RANGE]   RXRSPFLIT,
    output logic                          RXRSPFLITPEND,
    output logic                          RXDATFLITV,
    output logic [`CHIE_DAT_FLIT_RANGE]   RXDATFLIT,
    output logic                          RXDATFLITPEND,
    output logic                          RXSNPFLITV,
    output logic [`CHIE_SNP_FLIT_RANGE]   RXSNPFLIT,
    output logic                          RXSNPFLITPEND,

    // Credits coming back from DUT (DUT's "RX*LCRDV" -- ignored, we
    // assume the DUT eventually grants them; we just wait on the
    // FLITV-as-handshake convention used by rnf_link).
    input  logic                          RXRSPLCRDV,
    input  logic                          RXDATLCRDV,
    input  logic                          RXSNPLCRDV,

    // Link-active handshake (simple loopback: ack what DUT requests)
    input  logic                          TXLINKACTIVEREQ,
    output logic                          TXLINKACTIVEACK,
    output logic                          RXLINKACTIVEREQ,
    input  logic                          RXLINKACTIVEACK,
    input  logic                          TXACTIVE,
    output logic                          RXACTIVE
);

    // ── Credits + link-active are always-on for IP-level smoke testing ─
    // The DUT's rnf_link is heavily credit-paced; flooding it with
    // credits each cycle avoids stalls unrelated to the test scenario.
    // (TXRSPLCRDV / TXDATLCRDV / the link handshake: see the CHI link
    // model below, which replaces them when enabled.)

    // ── TXREQ link credits ─────────────────────────────────────────
    // Granted up to the CHI limit of 15 outstanding (a constant LCRDV
    // over-grants and wraps the RN-F's 4-bit credit counter).  The
    // count here is the RN-F's credits as seen from the responder:
    // +1 per LCRDV, -1 per TXREQ flit.  TXREQFLITV arrives a cycle
    // after the RN-F spends the credit, so the count is high by one at
    // most for one cycle -- it never over-grants.
    //
    // set_req_credit_hold(1) stops granting: once the RN-F has spent
    // what it holds, its next request waits in rnf_link with the
    // L1.5's decision already made.  Unit tests use it to snoop a line
    // while the request for it is stuck (cleanunique_credit_race).
    int unsigned req_crd_limit;
    bit          req_crd_hold;
    int unsigned req_crd_cnt;
    initial begin
        req_crd_limit = 15;
        req_crd_hold  = 1'b0;
    end

    task automatic set_req_credit_hold(input bit h);
        req_crd_hold = h;
    endtask

    task automatic set_req_credit_limit(input int unsigned n);
        req_crd_limit = (n > 15) ? 15 : n;
    endtask

    // ── CHI link model ─────────────────────────────────────────────
    // link_model_en (set_link_model(1), or +HNF_LINK_MODEL) replaces the
    // always-on credits and link handshake with a CHI link-layer model (CHI-E 14.6, link activation):
    //   * DUT TX -> us (REQ/RSP/DAT): TXLINKACTIVEACK follows
    //     TXLINKACTIVEREQ up at once, but on the way down stays high
    //     until the RN-F has given back every L-credit we granted
    //     (flits or LCrdReturn).  Credits are granted only in RxRun,
    //     up to 15 outstanding per channel.
    //   * us -> DUT RX (RSP/DAT/SNP): RXLINKACTIVEREQ follows the DUT's
    //     TXLINKACTIVEREQ, rising only once the DUT's RXLINKACTIVEACK
    //     is low (TxStop).  A pending snoop also raises it (and holds it
    //     up): the HN-F wakes the link itself, and the RN-F's TX link must
    //     follow (CHI-E 14.6).  Protocol flits go only in TxRun; in
    //     TxDeactivate every credit held is returned with LCrdReturn.
    // Set it before reset is released: the default mode over-grants
    // TXRSP credits, so the count is only exact from reset on.
    bit link_model_en = 1'b0;
    // Only ever sets it: a TB initial may have enabled it at time 0 too.
    initial if ($test$plusargs("HNF_LINK_MODEL")) link_model_en = 1'b1;

    task automatic set_link_model(input bit en);
        link_model_en = en;
    endtask

    int unsigned rsp_crd_cnt, dat_crd_cnt;      // TXRSP / TXDAT credits held by the RN-F (link model)

    // TXRSP / TXDAT credit limits (link model only: the default mode
    // grants every cycle and its counts are not exact).  Credits are
    // granted while the RN-F holds fewer than the limit, so 0 stops
    // granting and 1 lets one credit out per flit sent.  Unit test
    // tx_credit_hold uses them to run the RN-F out of TX credits.
    int unsigned rsp_crd_limit, dat_crd_limit;
    initial begin
        rsp_crd_limit = 15;
        dat_crd_limit = 15;
    end

    task automatic set_rsp_credit_limit(input int unsigned n);
        rsp_crd_limit = (n > 15) ? 15 : n;
    endtask

    task automatic set_dat_credit_limit(input int unsigned n);
        dat_crd_limit = (n > 15) ? 15 : n;
    endtask
    logic        txla_ack_q;                    // TXLINKACTIVEACK (link model)
    logic        rxla_req_q;                    // RXLINKACTIVEREQ (link model)
    // RxRun on the DUT's TX side: credits may be granted.
    wire tx_run = !link_model_en || (TXLINKACTIVEREQ && txla_ack_q);
    // RxRun -> RxStop needs every granted credit back.
    wire tx_crd_all_back = (req_crd_cnt == 0) && (rsp_crd_cnt == 0) && (dat_crd_cnt == 0);
    // TxRun / TxDeactivate on the DUT's RX side.
    wire rx_run   = !link_model_en || (RXLINKACTIVEREQ && RXLINKACTIVEACK);
    wire rx_deact = link_model_en && !RXLINKACTIVEREQ && RXLINKACTIVEACK;

    // L-credit return flits (opcode 0) carry no transaction.
    wire snp_flit_is_lcrdret = RXSNPFLIT[`CHIE_SNP_FLIT_OPCODE_RANGE] == `CHIE_SNPLCRDRETURN;
    wire txdat_is_lcrdret    = TXDATFLIT[`CHIE_DAT_FLIT_OPCODE_RANGE] == `CHIE_DATLCRDRETURN;

    assign TXRSPLCRDV = link_model_en ? (tx_run && rsp_crd_cnt < rsp_crd_limit) : 1'b1;

    assign TXREQLCRDV = rst_n && !req_crd_hold && (req_crd_cnt < req_crd_limit) && tx_run;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) req_crd_cnt <= 0;
        else        req_crd_cnt <= req_crd_cnt + (TXREQLCRDV ? 1 : 0) - (TXREQFLITV ? 1 : 0);
    end

    // ── TXDAT credit hold ──────────────────────────────────────────
    // TX_AWAIT_DATA_SEND runs from the DBIDResp arriving to the RN-F's
    // WriteData leaving -- a couple of cycles, so a snoop injected on
    // entry to the phase loses the race and only
    // (await_datasend, SnpClean, WriteBackFull) ever landed; the other
    // four snoop opcodes never did.  Withholding TXDAT link credit is
    // ordinary link-layer backpressure and holds the phase open long
    // enough for the snoop to arrive inside it.
    //
    // Keep the hold well under SNP_MON's 500-cycle timeout: it also
    // blocks SnpRespData, so an over-long hold would starve the very
    // snoop response the race is meant to produce.
    int unsigned datasend_hold;
    int unsigned txdat_hold_cnt;
    initial      datasend_hold = 0;

    task automatic set_datasend_hold(input int unsigned n);
        datasend_hold = n;
    endtask

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)                    txdat_hold_cnt <= 0;
        else if (RXRSPFLITV &&
                 (RXRSPFLIT[`CHIE_RSP_FLIT_OPCODE_RANGE] == `CHIE_DBIDRESP ||
                  RXRSPFLIT[`CHIE_RSP_FLIT_OPCODE_RANGE] == `CHIE_COMPDBIDRESP))
                                       txdat_hold_cnt <= datasend_hold;
        else if (txdat_hold_cnt != 0)  txdat_hold_cnt <= txdat_hold_cnt - 1;
    end

    assign TXDATLCRDV     = (txdat_hold_cnt == 0) &&
                            (!link_model_en || (tx_run && dat_crd_cnt < dat_crd_limit));
    assign TXLINKACTIVEACK = link_model_en ? txla_ack_q : TXLINKACTIVEREQ;
    assign RXLINKACTIVEREQ = link_model_en ? rxla_req_q : TXLINKACTIVEREQ;   // mirror DUT
    assign RXACTIVE        = TXACTIVE;          // mirror DUT

    always_ff @(posedge clk or negedge rst_n) begin : link_model
        if (!rst_n) begin
            rsp_crd_cnt <= 0;
            dat_crd_cnt <= 0;
            txla_ack_q  <= 1'b0;
        end
        else if (link_model_en) begin
            rsp_crd_cnt <= rsp_crd_cnt + (TXRSPLCRDV ? 1 : 0) - (TXRSPFLITV ? 1 : 0);
            dat_crd_cnt <= dat_crd_cnt + (TXDATLCRDV ? 1 : 0) - (TXDATFLITV ? 1 : 0);
            // Receiver: RxStop -> RxActivate -> RxRun at once; RxDeactivate
            // -> RxStop when every credit is back.
            if (TXLINKACTIVEREQ)       txla_ack_q <= 1'b1;
            else if (tx_crd_all_back)  txla_ack_q <= 1'b0;
            // Transmitter (rxla_req_q): see link_model_tx below.
        end
    end

    // ── Response programming API (testbench writes these) ──────────
    // The testbench picks the response shape *before* issuing the
    // memory op that produces the REQ.  When the DUT's TXREQ fires,
    // this responder consumes the directive and emits the chosen
    // response flit(s) automatically.
    typedef enum logic [3:0] {
        RESP_NONE,
        RESP_COMPDATA_UC,            // CompData_UC      (clean unique)
        RESP_COMPDATA_UD_PD,         // CompData_UD_PD   (dirty unique, pass-dirty)
        RESP_COMPDATA_SC,            // CompData_SC      (clean shared)
        RESP_COMPDATA_SD_PD,         // CompData_SD_PD   (dirty shared, pass-dirty)
        RESP_COMP,                   // Comp             (dataless / atomic store)
        RESP_COMP_UC,                // Comp_UC      (clean unique)
        RESP_COMP_UD_PD,         // Comp_UD_PD   (dirty unique, pass-dirty)
        RESP_COMP_SC,            // Comp_SC      (clean shared)
        RESP_COMP_SD_PD,         // Comp_SD_PD   (dirty shared, pass-dirty)
        RESP_DBIDRESP_THEN_COMP,     // DBIDResp -> wait WriteData -> Comp
        RESP_DBIDRESP_THEN_COMPDATA, // DBIDResp -> wait WriteData -> CompData
        RESP_COMPDBIDRESP,            // CompDBIDResp -> wait WriteData (combined)
        RESP_RETRYACK,
        RESP_PCRDGRANT,
        RESP_HOLD                    // take the REQ, send nothing: the TB answers
                                     //   it by hand with send_rsp_flit / send_dat_flit
    } resp_kind_e;

    // ── Per-response options (unit tests; the vector sweep leaves them 0) ──
    //   resperr  : RespErr of Comp / CompData / RespSepData / DataSepResp
    //              (2'b01 = EXOK, for an exclusive ReadClean / CleanUnique)
    //   beat_rev : CompData beats in reverse DataID order (e.g. 2 then 0)
    //   sep      : CompData_* directives sent as separate response + data:
    //              SEP_RSP_FIRST = RespSepData, then the DataSepResp beats;
    //              SEP_DAT_FIRST = the DataSepResp beats, then RespSepData.
    localparam logic [1:0] SEP_NONE = 2'd0, SEP_RSP_FIRST = 2'd1, SEP_DAT_FIRST = 2'd2;
    typedef struct packed {
        logic [1:0] resperr;
        logic       beat_rev;
        logic [1:0] sep;
    } resp_opt_t;

    // ── Directive slots ────────────────────────────────────────────
    // The data of a CompData directive is a full 64 B line image: it
    // seeds the line in memory if the line has never been written, and
    // the old value of an atomic is read from it at the request's offset.
    //
    // Two kinds of caller arm directives, and they mean different REQs:
    //   * PRE-ARM (default, head=0): "answer the next REQ I am about to
    //     cause" -- the pre-roll, probes, exerciser and directed tests
    //     call set_next_response_*() and then drive the CPU op.  The
    //     directive waits in the pre-arm slot and is attached to the
    //     next REQ that arrives (stored with it in the REQ queue).
    //   * HEAD ARM (head=1): "answer the oldest queued REQ that has no
    //     directive" -- the vector responder (req_responder) and the
    //     unit-test harness, which arm per REQ after seeing it.  Kept in
    //     the head slot; have_directive / head_needs_directive report it.
    // One shared slot made a pre-arm answer whatever REQ happened to be
    // queued (the exerciser's CompData_UD_PD went to a WriteNoSnpPtl still
    // waiting behind a held WriteBackFull) and let a REQ issued while a
    // directive was unconsumed get none, shifting every later answer.
    //
    // Tasks set the request variables + a pulse; always_ff blocks latch
    // them (avoids multi-driven variables).  Pre and head use separate
    // request variables so arms from two processes in one cycle cannot
    // clobber each other.  Re-arming an unconsumed slot overwrites it.
    resp_kind_e               req_resp;          // pre-arm request
    logic [511:0]             req_resp_data;
    resp_opt_t                req_resp_opt_snap;
    logic                     req_resp_pulse;
    resp_kind_e               hreq_resp;         // head-arm request
    logic [511:0]             hreq_resp_data;
    resp_opt_t                hreq_resp_opt_snap;
    logic                     hreq_resp_pulse;

    resp_opt_t                req_resp_opt = '0;   // sticky: applies to every later directive

    // Pre-arm slot: waits for the next REQ.
    resp_kind_e               pre_resp;
    logic [511:0]             pre_resp_data;
    resp_opt_t                pre_resp_opt;
    logic                     pre_valid;
    // Head slot: for the oldest queued REQ without an attached directive.
    resp_kind_e               head_resp;
    logic [511:0]             head_resp_data;
    resp_opt_t                head_resp_opt;
    logic                     have_directive;    // head slot armed, not yet consumed

    initial begin
        req_resp_pulse  = 1'b0;
        hreq_resp_pulse = 1'b0;
    end

    // Options for the directives armed from now on (until changed).
    task automatic set_next_response_opts(input logic [1:0] resperr,
                                          input bit         beat_rev,
                                          input logic [1:0] sep);
        req_resp_opt = '{resperr: resperr, beat_rev: beat_rev, sep: sep};
    endtask

    task automatic arm_directive(input resp_kind_e   k,
                                 input logic [511:0] d,
                                 input bit           head);
        if (head) begin
            hreq_resp          = k;
            hreq_resp_data     = d;
            hreq_resp_opt_snap = req_resp_opt;
            hreq_resp_pulse    = 1'b1;
            @(posedge clk);
            hreq_resp_pulse    = 1'b0;
        end
        else begin
            req_resp           = k;
            req_resp_data      = d;
            req_resp_opt_snap  = req_resp_opt;
            req_resp_pulse     = 1'b1;
            @(posedge clk);
            req_resp_pulse     = 1'b0;
        end
    endtask

    // head=1: answer the oldest queued REQ (see above); default 0 =
    // pre-arm for the next REQ.
    task automatic set_next_response_hold(input bit head = 1'b0);
        arm_directive(RESP_HOLD, 512'h0, head);
    endtask
    task automatic set_next_response_compdata_uc(input logic [511:0] data, input bit head = 1'b0);
        arm_directive(RESP_COMPDATA_UC, data, head);
    endtask
    task automatic set_next_response_compdata_ud_pd(input logic [511:0] data, input bit head = 1'b0);
        arm_directive(RESP_COMPDATA_UD_PD, data, head);
    endtask
    task automatic set_next_response_compdata_sc(input logic [511:0] data, input bit head = 1'b0);
        arm_directive(RESP_COMPDATA_SC, data, head);
    endtask
    task automatic set_next_response_compdata_sd_pd(input logic [511:0] data, input bit head = 1'b0);
        arm_directive(RESP_COMPDATA_SD_PD, data, head);
    endtask
    task automatic set_next_response_comp(input bit head = 1'b0);
        arm_directive(RESP_COMP, 512'h0, head);
    endtask
    task automatic set_next_response_comp_uc(input bit head = 1'b0);
        arm_directive(RESP_COMP_UC, 512'h0, head);
    endtask
    task automatic set_next_response_dbidresp_then_comp(input bit head = 1'b0);
        arm_directive(RESP_DBIDRESP_THEN_COMP, 512'h0, head);
    endtask

    // Combined completion: one CompDBIDResp instead of the split
    // DBIDResp ... Comp pair.  rx_control.sv:1877 handles the opcode,
    // but nothing in this TB emitted it, so cp_phase_seq's
    // SEQ_WRITE_COMBINED bin and the whole WRITE_COMBINED column of
    // x_op_seq were unreachable for want of stimulus.
    task automatic set_next_response_compdbidresp(input bit head = 1'b0);
        arm_directive(RESP_COMPDBIDRESP, 512'h0, head);
    endtask

    task automatic set_next_response_dbidresp_then_compdata(input logic [511:0] data, input bit head = 1'b0);
        arm_directive(RESP_DBIDRESP_THEN_COMPDATA, data, head);
    endtask

    task automatic set_next_response_retryack(input bit head = 1'b0);
        arm_directive(RESP_RETRYACK, 512'h0, head);
    endtask

    task automatic set_next_response_pcrdgrant(input bit head = 1'b0);
        arm_directive(RESP_PCRDGRANT, 512'h0, head);
    endtask

    // ── Forward declaration: resp_start is computed in the response
    //    FSM below but consumed by the always_ffs next.  Some Questa
    //    MFCU paths reject forward net references; declare here so it's
    //    visible before its first use.
    logic resp_start;   // FSM leaves S_IDLE: a transaction is taken on
    logic start_from_head;  // ... and uses the head slot (no attached directive)

    // ── Directive slots: latch + per-transaction snapshot ─────────
    // When the FSM takes a transaction on (resp_start) it copies the
    // directive -- the one attached to the REQ, else the head slot --
    // into cur_resp / cur_resp_data / cur_resp_opt, and every send state
    // reads only those, so arming the next operation while a response is
    // still being held (resp_delay) cannot change the response in flight.
    // (Before this snapshot, the replay exerciser's
    // set_next_response_compdata_ud_pd() landed during a CleanUnique's
    // delay window and the CleanUnique went out as Comp_I.)
    resp_kind_e               cur_resp;
    logic [511:0]             cur_resp_data;
    resp_opt_t                cur_resp_opt;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            head_resp      <= RESP_NONE;
            head_resp_data <= 512'h0;
            head_resp_opt  <= '0;
            have_directive <= 1'b0;
        end
        else if (hreq_resp_pulse) begin   // wins over a same-cycle consume
            head_resp      <= hreq_resp;
            head_resp_data <= hreq_resp_data;
            head_resp_opt  <= hreq_resp_opt_snap;
            have_directive <= 1'b1;
        end
        else if (resp_start && start_from_head) begin
            have_directive <= 1'b0;
        end
    end

    // ── REQ capture: FIFO + per-transaction snapshot ───────────────
    // Every REQ is queued; the FSM takes the oldest one when it starts a
    // transaction and its fields are copied to captured_*, which the
    // send states use.  A single capture register let a second REQ
    // issued while the first was still being answered overwrite the
    // TxnID/address in flight, and the second REQ was then dropped when
    // the first completed.
    typedef struct packed {
        logic [11:0] txnid;
        logic [6:0]  opcode;
        logic [39:0] line;
        logic [2:0]  size;
        logic [5:0]  off;
        logic        expcompack;
        logic        excl;           // REQ Excl bit (SnoopMe for atomics)
        logic        dir_v;          // a pre-armed directive is attached
        resp_kind_e  dir_resp;
        resp_opt_t   dir_opt;
        logic [511:0] dir_data;
    } req_ent_t;

    localparam int REQQ_DEPTH = 16;
    req_ent_t                      reqq [REQQ_DEPTH];
    logic [$clog2(REQQ_DEPTH)-1:0] reqq_wr, reqq_rd;
    logic [$clog2(REQQ_DEPTH):0]   reqq_cnt;

    logic [11:0]                captured_txnid;
    logic [6:0]                 captured_opcode;
    logic [39:0]                captured_line;
    logic [2:0]                 captured_size;   // CHI Size: log2 of bytes (3'd3 = 8 B, 3'd6 = 64 B)
    logic [5:0]                 captured_off;    // byte offset of Addr within the 64 B line
    logic                       captured_expcompack;  // REQ.ExpCompAck: a CompAck will follow the completion
    logic                       req_waiting;     // a queued REQ has no response started yet
    logic                       have_req;        // a REQ is queued or being answered (assigned below)

    // A pre-arm is attached only to a REQ whose opcode it can answer
    // (CompData to a read, Comp to a dataless request, ...).  Otherwise it
    // stays pending for the next REQ: a probe whose load hit locally left
    // its CompData armed, and the next REQ -- often an eviction
    // WriteBack -- took it and wedged.  RetryAck / PCrdGrant / HOLD fit
    // any REQ.
    function automatic bit pre_fits(input resp_kind_e k, input logic [6:0] op);
        automatic bit rd  = (op inside {7'h01, 7'h02, 7'h03, 7'h04, 7'h07, 7'h26});
        automatic bit dl  = (op inside {[7'h08:7'h0d]});
        automatic bit wr  = (op inside {[7'h14:7'h1d]});
        automatic bit ast = (op inside {[7'h28:7'h2f]});
        automatic bit ald = (op inside {[7'h30:7'h39]});
        case (k)
            RESP_COMPDATA_UC, RESP_COMPDATA_UD_PD,
            RESP_COMPDATA_SC, RESP_COMPDATA_SD_PD:  return rd;
            RESP_COMP, RESP_COMP_UC, RESP_COMP_UD_PD,
            RESP_COMP_SC, RESP_COMP_SD_PD:          return dl;
            RESP_COMPDBIDRESP:                      return wr;
            RESP_DBIDRESP_THEN_COMP:                return wr || ast;
            RESP_DBIDRESP_THEN_COMPDATA:            return ald;
            default:                                return 1'b1;
        endcase
    endfunction
    wire pre_attach = pre_valid && pre_fits(pre_resp, TXREQFLIT[`CHIE_REQ_FLIT_OPCODE_RANGE]);

    // ReqLCrdReturn (0x00) / PCrdReturn are credit returns, not
    // requests: they get no answer and are not queued.
    wire req_push = TXREQFLITV &&
                    TXREQFLIT[`CHIE_REQ_FLIT_OPCODE_RANGE] != 7'h00 &&
                    TXREQFLIT[`CHIE_REQ_FLIT_OPCODE_RANGE] != `CHIE_PCRDRETURN;
    assign req_waiting = (reqq_cnt != 0);
    // The oldest REQ can start: it carries a pre-armed directive, or the
    // head slot is armed.  start_* is the directive it will get.
    wire          head_dir_v      = req_waiting && reqq[reqq_rd].dir_v;
    assign        start_from_head = !reqq[reqq_rd].dir_v;
    wire          start_ready     = req_waiting && (reqq[reqq_rd].dir_v || have_directive);
    resp_kind_e   start_resp;
    resp_opt_t    start_opt;
    always_comb begin
        start_resp = reqq[reqq_rd].dir_v ? reqq[reqq_rd].dir_resp : head_resp;
        start_opt  = reqq[reqq_rd].dir_v ? reqq[reqq_rd].dir_opt  : head_resp_opt;
    end
    // The oldest REQ is waiting with no directive: the TB must head-arm.
    wire          head_needs_directive = req_waiting && !reqq[reqq_rd].dir_v && !have_directive;
    // Opcode of the oldest queued REQ: the one the next directive will
    // answer.  The TB arms a directive for it while req_waiting &&
    // !have_directive (rnf_ip_tb.sv, req_responder), so every REQ gets
    // exactly one directive, in order, even with several REQs queued.
    wire [6:0] head_req_opcode = reqq[reqq_rd].opcode;
    // The oldest REQ is an Exclusive access (CHI-E 6.3).  The Excl field
    // shares its bit with SnoopMe, so only the opcodes that may carry
    // Excl count: ReadClean, ReadShared, ReadNotSharedDirty, CleanUnique,
    // MakeReadUnique, ReadNoSnp, WriteNoSnp(Full/Ptl).
    wire       head_req_excl   = reqq[reqq_rd].excl &&
                                 (reqq[reqq_rd].opcode inside
                                  {7'h01, 7'h02, 7'h26, 7'h0b, 7'h41, 7'h04, 7'h1c, 7'h1d});

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            reqq_wr         <= '0;
            reqq_rd         <= '0;
            reqq_cnt        <= '0;
            captured_txnid  <= '0;
            captured_opcode <= '0;
            captured_line   <= '0;
            captured_size   <= '0;
            captured_off    <= '0;
            captured_expcompack <= 1'b0;
            cur_resp        <= RESP_NONE;
            cur_resp_data   <= 512'h0;
            cur_resp_opt    <= '0;
        end
        else begin
            if (req_push) begin
                if (reqq_cnt == REQQ_DEPTH)
                    $error("[HNF] request FIFO overflow (%0d outstanding), REQ txnid=0x%03h dropped",
                           REQQ_DEPTH, TXREQFLIT[`CHIE_REQ_FLIT_TXNID_RANGE]);
                else begin
                    reqq[reqq_wr] <= '{txnid:  TXREQFLIT[`CHIE_REQ_FLIT_TXNID_RANGE],
                                       opcode: TXREQFLIT[`CHIE_REQ_FLIT_OPCODE_RANGE],
                                       line:   TXREQFLIT[`CHIE_REQ_FLIT_ADDR_RANGE] & ~40'h3F,
                                       size:   TXREQFLIT[`CHIE_REQ_FLIT_SIZE_RANGE],
                                       off:    TXREQFLIT[`CHIE_REQ_FLIT_ADDR_RANGE] & 40'h3F,
                                       expcompack: TXREQFLIT[`CHIE_REQ_FLIT_EXPCOMPACK_RANGE],
                                       excl:       TXREQFLIT[`CHIE_REQ_FLIT_EXCL_RANGE],
                                       // A pending pre-arm belongs to this REQ.
                                       dir_v:    pre_attach,
                                       dir_resp: pre_resp,
                                       dir_opt:  pre_resp_opt,
                                       dir_data: pre_resp_data};
                    reqq_wr <= reqq_wr + 1'b1;
                end
            end
            if (resp_start) begin
                captured_txnid  <= reqq[reqq_rd].txnid;
                captured_opcode <= reqq[reqq_rd].opcode;
                captured_line   <= reqq[reqq_rd].line;
                captured_size   <= reqq[reqq_rd].size;
                captured_off    <= reqq[reqq_rd].off;
                captured_expcompack <= reqq[reqq_rd].expcompack;
                cur_resp        <= start_resp;
                cur_resp_data   <= reqq[reqq_rd].dir_v ? reqq[reqq_rd].dir_data : head_resp_data;
                cur_resp_opt    <= start_opt;
                reqq_rd         <= reqq_rd + 1'b1;
            end
            reqq_cnt <= reqq_cnt + ((req_push && reqq_cnt != REQQ_DEPTH) ? 1 : 0)
                                 - (resp_start ? 1 : 0);
        end
    end

    // Pre-arm slot: a pre-arm waits here and is attached to the next REQ
    // queued (req_push copies it into the entry); a new pre-arm while
    // one is pending overwrites it.
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pre_valid     <= 1'b0;
            pre_resp      <= RESP_NONE;
            pre_resp_data <= 512'h0;
            pre_resp_opt  <= '0;
        end
        else if (req_resp_pulse) begin
            pre_valid     <= 1'b1;
            pre_resp      <= req_resp;
            pre_resp_data <= req_resp_data;
            pre_resp_opt  <= req_resp_opt_snap;
        end
        else if (req_push && reqq_cnt != REQQ_DEPTH && pre_attach)
            pre_valid     <= 1'b0;
    end

    // ── Backing memory ─────────────────────────────────────────────
    // Without this the responder discarded every CopyBackWrData payload
    // and served CompData from `next_resp_data` (default 512'h0), so a
    // line that was written back and re-read came back as zeros.  The
    // TB's MEM_ORACLE models write-back memory, so it could not tell a
    // genuine lost store from a legitimate refill — every such case
    // showed up as a false "RN-F returned stale/wrong data".
    //
    // Policy:
    //   * absorb CopyBackWrData (the cacheable writeback path) only.
    //     NonCopyBackWrData carries atomic operands and NC-write data,
    //     which are not a plain line image -- absorbing those would put
    //     the operand, not the result, into memory.
    //   * serve CompData from memory once a line is known; on the first
    //     read of a line, seed it from the directive constant so the
    //     clean/dirty payloads the vectors program still appear.
    logic [511:0] mem       [logic [39:0]];
    logic         mem_valid [logic [39:0]];
    logic [39:0]  line_by_txnid [logic [11:0]];
    logic [6:0]   opc_by_txnid  [logic [11:0]];

    // Blocking assignments: Questa rejects non-blocking writes to
    // associative-array elements.  TB-only scoreboard state, not
    // synthesised, so intra-block ordering races do not matter.
    always @(posedge clk) if (rst_n && TXREQFLITV &&
                              TXREQFLIT[`CHIE_REQ_FLIT_OPCODE_RANGE] != 7'h00 &&
                              TXREQFLIT[`CHIE_REQ_FLIT_OPCODE_RANGE] != `CHIE_PCRDRETURN)
    begin : req_line_track    // credit returns (TxnID 0) are not requests
        line_by_txnid[TXREQFLIT[`CHIE_REQ_FLIT_TXNID_RANGE]] =
            TXREQFLIT[`CHIE_REQ_FLIT_ADDR_RANGE] & ~40'h3F;
        opc_by_txnid[TXREQFLIT[`CHIE_REQ_FLIT_TXNID_RANGE]] =
            TXREQFLIT[`CHIE_REQ_FLIT_OPCODE_RANGE];
    end

    localparam int DAT_BYTES = CHIE_DATA_WIDTH_PARAM/8;     // bytes per DAT flit

    // Line address of the snoop currently outstanding.  SnpRespData*
    // carries the dirty line back to the HN-F but is tagged with the
    // *snoop's* TXNID, so it cannot be looked up in line_by_txnid.
    // Single snoop in flight in this env (see inject_snoop below).
    // Sourced from the RXSNPFLIT output port rather than
    // pending_snp_flit, which is declared further down the file.
    logic [39:0] snp_line;
    always @(posedge clk) if (rst_n && RXSNPFLITV && !snp_flit_is_lcrdret)
        snp_line = {RXSNPFLIT[`CHIE_SNP_FLIT_ADDR_RANGE], 3'b000} & ~40'h3F;

    always @(posedge clk) if (rst_n && TXDATFLITV) begin : wrdata_absorb
        automatic logic [3:0]   dop = TXDATFLIT[`CHIE_DAT_FLIT_OPCODE_RANGE];
        automatic logic [11:0]  dtid = TXDATFLIT[`CHIE_DAT_FLIT_TXNID_RANGE];
        automatic bit is_wb   = (dop == `CHIE_COPYBACKWRDATA);
        automatic bit is_snpd = (dop == `CHIE_SNPRESPDATA) ||
                                (dop == `CHIE_SNPRESPDATAPTL) ||
                                (dop == `CHIE_SNPRESPDATAFWDED);
        // NonCopyBackWrData carries both atomic operands and
        // writethrough (WriteUnique / WriteNoSnp) data.  Absorb it only
        // for the write opcodes -- an atomic's operand is not the
        // resulting line value, so storing it would corrupt memory.
        automatic bit is_ncbw = (dop == `CHIE_NONCOPYBACKWRDATA) &&
                                opc_by_txnid.exists(dtid) &&
                                (opc_by_txnid[dtid] == 7'h18 ||
                                 opc_by_txnid[dtid] == 7'h19 ||
                                 opc_by_txnid[dtid] == 7'h1c ||
                                 opc_by_txnid[dtid] == 7'h1d);
        if (((is_wb || is_ncbw) && line_by_txnid.exists(dtid)) || is_snpd) begin
            automatic logic [39:0]  line = is_snpd ? snp_line : line_by_txnid[dtid];
            automatic logic [1:0]   did  = TXDATFLIT[`CHIE_DAT_FLIT_DATAID_RANGE];
            automatic logic [CHIE_DATA_WIDTH_PARAM-1:0] pay  = TXDATFLIT[`CHIE_DAT_FLIT_DATA_RANGE];
            automatic logic [CHIE_BE_WIDTH_PARAM-1:0]  be   = TXDATFLIT[`CHIE_DAT_FLIT_BE_RANGE];
            automatic int           base = did*16;
            if (!mem_valid.exists(line)) begin
                mem[line]       = 512'h0;
                mem_valid[line] = 1'b1;
            end
            for (int i = 0; i < DAT_BYTES; i++)
                if (be[i]) mem[line][8*(base + i) +: 8] = pay[8*i +: 8];
        end
    end

    // Returns the DAT-bus-wide chunk of the line starting at `byte_off`,
    // seeding the line from `fallback` (the directive's line image) if it
    // has never been written.
    function automatic logic [CHIE_DATA_WIDTH_PARAM-1:0] fetch_line_chunk(
        input logic [39:0]  line,
        input logic [5:0]   byte_off,
        input logic [511:0] fallback
    );
        if (!mem_valid.exists(line)) begin
            mem[line]       = fallback;
            mem_valid[line] = 1'b1;
        end
        return mem[line][8*byte_off +: CHIE_DATA_WIDTH_PARAM];
    endfunction

    // Give a line a full 64 B image before its first read, so a test can
    // use different bytes in each half (the directive images repeat one
    // 32 B pattern, which cannot show swapped or misplaced beats).
    function automatic void preload_line(input logic [39:0] line, input logic [511:0] data);
        mem[line & ~40'h3F]       = data;
        mem_valid[line & ~40'h3F] = 1'b1;
    endfunction

    function automatic logic [511:0] peek_line(input logic [39:0] line);
        return mem_valid.exists(line & ~40'h3F) ? mem[line & ~40'h3F] : 'x;
    endfunction

    // ── DAT beat geometry (CHI E.b data packetization) ─────────────
    // A data response carries max(1, 2^Size / (DataWidth/8)) flits that
    // cover the Size-aligned container holding Addr.  Each flit's DataID
    // is Addr[5:4] of the first byte it carries, so it names the 128-bit
    // chunk(s) of the line the flit holds.  Examples for the 256-bit bus:
    //   64 B read (ReadShared/Unique/Clean) -> 2 flits, DataID 0 then 2
    //    8 B ReadNoSnp at line offset 0x28  -> 1 flit,  DataID 2

    logic [6:0]  xfer_bytes;      // bytes transferred: Size, at least one flit
    int unsigned dat_beats;       // DAT flits in this response
    logic [5:0]  xfer_base;       // line offset of the Size-aligned container
    always_comb begin
        xfer_bytes = (captured_size >= 3'd6) ? 7'd64 : (7'd1 << captured_size);
        if (xfer_bytes < DAT_BYTES) xfer_bytes = 7'(DAT_BYTES);
        dat_beats  = xfer_bytes / DAT_BYTES;
        xfer_base  = captured_off & ~(6'(xfer_bytes - 7'd1));
    end

    // ── Response state machine ─────────────────────────────────────
    typedef enum logic [3:0] {
        S_IDLE,
        S_SEND_COMPDATA,               // dat_beats CompData flits
        S_SEND_COMP,
        S_SEND_DBIDRESP,
        S_SEND_COMPDBID,
        S_WAIT_WRITEDATA,
        S_SEND_COMP_AFTER_WRDATA,
        S_SEND_COMPDATA_AFTER_WRDATA,  // dat_beats CompData flits (atomic old value)
        S_SEND_RETRYACK,
        S_SEND_PCRDGRANT,
        S_SEND_RESPSEP,                // RespSepData (with separate DataSepResp beats)
        S_HOLD                         // RESP_HOLD: REQ taken, the TB answers it
    } state_e;

    state_e state, state_n;
    assign resp_start = (state == S_IDLE) && (state_n != S_IDLE);
    // "The DUT has a REQ in flight": queued or being answered.  Used by
    // the TB (inject_env_snoop) to land snoops inside a transaction.
    assign have_req   = req_waiting || (state != S_IDLE);

    // Beat counter for the CompData send states.  Declared here because
    // the delay counter below reloads on every beat sent.
    logic [1:0] dat_beat;         // index of the next flit to send
    logic       dat_beat_fire;    // a CompData flit is driven this cycle
    logic       last_dat_beat;    // the flit driven now is the final one
    logic [5:0] dat_byte_off;     // line offset of the flit driven now

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) state <= S_IDLE;
        else        state <= state_n;
    end

    // ── Snoop / completion ordering (CHI-E.b 4.11.2) ───────────────
    // Home is the ordering point for a line, and two rules fix where a
    // snoop may land relative to the RN-F's own transaction:
    //   (a) While a snoop to the line is outstanding (sent, response not
    //       yet received), no completion for that line may be sent --
    //       only RetryAck / PCrdGrant / DBIDResp (WriteUnique, atomics).
    //   (b) Once a completion is sent, no snoop to the line until the
    //       CompAck (reads, dataless) or WriteData (CopyBack) arrives.
    // So a snoop may cross the RN-F's request -- arrive while the request
    // is pending, before any completion (5.6.1, CopyBack-snoop hazard) --
    // but never between the completion and the CompAck / WriteData.
    //
    // The responder used to send completions and snoops independently,
    // which produced both illegal orderings.  Now:
    //   * snpt_* tracks snoops on the wire; a completion (Comp, CompData,
    //     CompDBIDResp, RespSepData, first DataSepResp beat) to a line
    //     with an outstanding snoop is held until the snoop response.
    //   * owet_* tracks completions still owed a CompAck / WriteData; a
    //     snoop to such a line stays in the pending slot until they
    //     arrive.
    //   * A snoop also waits while an earlier snoop to the same line is
    //     unanswered: Home orders the transactions to a line (4.11.2),
    //     and the vectors' model has one pending snoop at a time.  The
    //     TB injects the next snoop without waiting for the response,
    //     which put two snoops to one line on the wire together.
    // Delaying either message is always legal for Home, so this only
    // removes orderings.  Flits hand-built with send_rsp_flit /
    // send_dat_flit (RESP_HOLD) bypass both checks; the test that builds
    // them owns their order.  +HNF_NO_SNP_ORDER restores the old,
    // unordered behaviour (robustness experiments only: not CHI-legal).
    bit snp_order_en, order_trace;
    initial snp_order_en = !$test$plusargs("HNF_NO_SNP_ORDER");
    initial order_trace  = $test$plusargs("HNF_ORDER_TRACE");   // log table updates

    // A hold longer than this is a deadlock, not latency: the RN-F must
    // answer a snoop without waiting for its own request (4.11.1), and
    // must send CompAck / WriteData after a completion.
    localparam int unsigned ORDER_HOLD_LIMIT = 1000;

    localparam int SNPT_N = 8;          // snoops on the wire
    logic        snpt_v     [SNPT_N];
    logic [11:0] snpt_txnid [SNPT_N];
    logic [39:0] snpt_line  [SNPT_N];
    logic [2:0]  snpt_beats [SNPT_N];   // SnpRespData* beats received so far

    localparam int OWET_N = 8;          // completions owed a CompAck / WriteData
    logic        owet_v     [OWET_N];
    logic [11:0] owet_dbid  [OWET_N];   // CompAck / WriteData carry TxnID = DBID
    logic [39:0] owet_line  [OWET_N];
    logic        owet_ack   [OWET_N];   // CompAck still owed
    logic [2:0]  owet_wr    [OWET_N];   // WriteData beats still owed

    localparam int unsigned LINE_BEATS = 64 / DAT_BYTES;

    function automatic logic [39:0] snp_flit_line(input logic [`CHIE_SNP_FLIT_RANGE] f);
        return {f[`CHIE_SNP_FLIT_ADDR_RANGE], 3'b000} & ~40'h3F;
    endfunction

    function automatic bit snp_out_on(input logic [39:0] line);
        for (int i = 0; i < SNPT_N; i++)
            if (snpt_v[i] && snpt_line[i] == line) return 1'b1;
        return 1'b0;
    endfunction

    function automatic bit owed_on(input logic [39:0] line);
        for (int i = 0; i < OWET_N; i++)
            if (owet_v[i] && owet_line[i] == line) return 1'b1;
        return 1'b0;
    endfunction

    // The send state is about to drive the transaction's FIRST
    // completion flit (later beats of the same CompData follow freely:
    // the completion has already started).
    logic compl_first, compl_first_dat, compl_hold;
    always_comb begin
        compl_first     = 1'b0;
        compl_first_dat = 1'b0;
        unique case (state)
            S_SEND_COMPDATA: begin
                compl_first     = (dat_beat == '0) && (cur_resp_opt.sep != SEP_RSP_FIRST);
                compl_first_dat = 1'b1;
            end
            S_SEND_COMPDATA_AFTER_WRDATA: begin
                compl_first     = (dat_beat == '0);
                compl_first_dat = 1'b1;
            end
            S_SEND_RESPSEP:   compl_first = (cur_resp_opt.sep == SEP_RSP_FIRST);
            S_SEND_COMP,
            S_SEND_COMPDBID,
            S_SEND_COMP_AFTER_WRDATA: compl_first = 1'b1;
            default: ;
        endcase
        compl_hold = snp_order_en && compl_first && snp_out_on(captured_line);
    end

    // ── RX-channel credit tracking ─────────────────────────────────
    // The new (post-2026-07 merge) DUT drains its initial credit pool
    // via explicit LCRDV pulses shortly after reset (~7 pulses per
    // channel).  Older RTL kept them implicit — we compensated with
    // `<= XP_LCRD_NUM_PARAM` at reset.  Doing that on the new RTL
    // double-counts (start=15 + 7 grants = 22) and we ship flits into
    // an over-committed buffer.  Start at 0 and rely on LCRDV.
    int unsigned rxrsp_credit, rxdat_credit, rxsnp_credit;
    // The counts above see a flit one cycle after it was driven (FLITV is
    // registered), so a flit on the wire this cycle has not been taken off
    // yet.  Sending is gated on the credits left after it; otherwise two
    // back-to-back flits could spend the same last credit (the RN-F grants
    // a single RXRSP credit).
    wire rxrsp_crd_avail = rxrsp_credit > (RXRSPFLITV ? 1 : 0);
    wire rxdat_crd_avail = rxdat_credit > (RXDATFLITV ? 1 : 0);
    wire rxsnp_crd_avail = rxsnp_credit > (RXSNPFLITV ? 1 : 0);
    // Protocol flits only in TxRun (always, without the link model).
    wire rxrsp_crd_left = rx_run && rxrsp_crd_avail;
    wire rxdat_crd_left = rx_run && rxdat_crd_avail;
    wire rxsnp_crd_left = rx_run && rxsnp_crd_avail;
    // TxDeactivate: hand back each credit held with an LCrdReturn flit
    // (all-zero flit: opcode 0 on RSP / DAT / SNP).
    wire rsp_lcrd_ret = rx_deact && rxrsp_crd_avail;
    wire dat_lcrd_ret = rx_deact && rxdat_crd_avail;
    wire snp_lcrd_ret = rx_deact && rxsnp_crd_avail;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rxrsp_credit <= 0;
            rxdat_credit <= 0;
            rxsnp_credit <= 0;
        end else begin
            rxrsp_credit <= rxrsp_credit
                          + (RXRSPLCRDV ? 1 : 0)
                          - (RXRSPFLITV ? 1 : 0);
            rxdat_credit <= rxdat_credit
                          + (RXDATLCRDV ? 1 : 0)
                          - (RXDATFLITV ? 1 : 0);
            rxsnp_credit <= rxsnp_credit
                          + (RXSNPLCRDV ? 1 : 0)
                          - (RXSNPFLITV ? 1 : 0);
        end
    end
    // ── Programmable response delay ────────────────────────────────
    // With a zero-delay responder every transaction completes within a
    // few cycles of its TXREQ, so TX_AWAIT_RSP never lasts long enough
    // for an injected snoop to land in it, and fast ops (ReadClean,
    // AtomicLoad) are never outstanding when a snoop arrives.  That left
    // cp_tx_phase_when_snoop.await_rsp, cp_tx_op_during_snoop.ReadClean
    // and .AtomicLoad at zero hits, which in turn blocked 60 of the 87
    // missing x_race cells.
    //
    // CHI places no upper bound on completer latency, so holding the
    // response is legal stimulus rather than a coverage trick.  Keep the
    // value well under the 500-cycle SNP_MON timeout: the point is to
    // overlap a snoop with an outstanding transaction, not to stall the
    // link.
    int unsigned resp_delay;      // cycles to hold before driving a flit
    int unsigned delay_cnt;
    initial      resp_delay = 0;

    task automatic set_response_delay(input int unsigned n);
        resp_delay = n;
    endtask

    // The delay is CONSTANT on purpose.  Two ways of varying it were
    // measured and both were worse:
    //   * TB look-ahead, delaying only transactions a snoop was about to
    //     race: 245 bins, 32 failures.
    //   * per-REQ alternation inside this module:                245 bins, 31 failures.
    //   * constant delay:                                        251 bins,  1 failure.
    // Variable latency, not latency itself, is what breaks the run --
    // both variants produced ~30 MEM_ORACLE failures that the constant
    // delay does not.  Known cost of the constant window: it puts a
    // snoop inside essentially every transaction, so
    // cp_snoop_seen_during loses its "no snoop" arm and x_op_seq drops
    // from 19 bins to 12.  Net is still +17 bins.  Recovering those 7
    // wants a second sweep pass with +NO_RACE_WINDOW and a UCDB merge,
    // not a variable delay.
    //
    // Reload on every state change and every CompData beat sent, so each
    // send state (and each CompData beat) serves its own delay; count
    // down otherwise.
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)                                  delay_cnt <= 0;
        else if (state != state_n || dat_beat_fire)  delay_cnt <= resp_delay;
        else if (delay_cnt != 0)                     delay_cnt <= delay_cnt - 1;
    end
    wire delay_done = (delay_cnt == 0);

    // Gate BOTH the FSM transition and the flit drive.  Gating only the
    // transition would leave the always_ff below driving FLITV every
    // cycle it sat in a send state with credit, emitting duplicate flits.
    // compl_hold (above) keeps a completion off the wire while a snoop
    // to its line is outstanding.
    wire have_rsp_credit = rxrsp_crd_left && delay_done && !compl_hold;
    wire have_dat_credit = rxdat_crd_left && delay_done && !compl_hold;
    // The first completion flit goes out this cycle.
    wire compl_first_fire = compl_first && (compl_first_dat ? have_dat_credit
                                                            : have_rsp_credit);
    wire have_snp_credit = rxsnp_crd_left;

    assign dat_beat_fire = (state == S_SEND_COMPDATA || state == S_SEND_COMPDATA_AFTER_WRDATA)
                           && have_dat_credit;
    assign last_dat_beat = (dat_beat == dat_beats - 1);
    assign dat_byte_off  = xfer_base + 6'((cur_resp_opt.beat_rev ? (dat_beats - 1 - dat_beat)
                                                                 : dat_beat) * DAT_BYTES);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)                 dat_beat <= '0;
        else if (state != state_n)  dat_beat <= '0;      // entering or leaving a send state
        else if (dat_beat_fire)     dat_beat <= dat_beat + 2'd1;
    end

    always_comb begin
        state_n = state;
        unique case (state)
            S_IDLE: begin
                if (start_ready) begin
                    unique case (start_resp)
                        RESP_COMPDATA_UC,
                        RESP_COMPDATA_UD_PD,
                        RESP_COMPDATA_SC,
                        RESP_COMPDATA_SD_PD: state_n = (start_opt.sep == SEP_RSP_FIRST)
                                                       ? S_SEND_RESPSEP : S_SEND_COMPDATA;
                        RESP_HOLD:           state_n = S_HOLD;
                        RESP_COMP, RESP_COMP_UC:           state_n = S_SEND_COMP;
                        RESP_DBIDRESP_THEN_COMP,
                        RESP_DBIDRESP_THEN_COMPDATA: state_n = S_SEND_DBIDRESP;
                        RESP_COMPDBIDRESP:           state_n = S_SEND_COMPDBID;
                        RESP_RETRYACK:           state_n = S_SEND_RETRYACK;
                        RESP_PCRDGRANT:           state_n = S_SEND_PCRDGRANT;
                        default:             state_n = S_IDLE;
                    endcase
                end
            end
            // Stay in send states until credit is available so the flit
            // we drive in the always_ff below is guaranteed to be
            // accepted by the DUT.
            S_SEND_COMPDATA: if (have_dat_credit && last_dat_beat)
                                 state_n = (cur_resp_opt.sep == SEP_DAT_FIRST) ? S_SEND_RESPSEP : S_IDLE;
            S_SEND_RESPSEP:  if (have_rsp_credit)
                                 state_n = (cur_resp_opt.sep == SEP_RSP_FIRST) ? S_SEND_COMPDATA : S_IDLE;
            S_HOLD:                               state_n = S_IDLE;
            S_SEND_COMP:     if (have_rsp_credit) state_n = S_IDLE;
            S_SEND_DBIDRESP: if (have_rsp_credit) state_n = S_WAIT_WRITEDATA;
            S_SEND_COMPDBID: if (have_rsp_credit) state_n = S_WAIT_WRITEDATA;
            S_WAIT_WRITEDATA: if (TXDATFLITV && !txdat_is_lcrdret) begin
                // CompDBIDResp already carried the completion, so the
                // transaction ends with the WriteData -- no trailing Comp.
                state_n = (cur_resp == RESP_COMPDBIDRESP)
                          ? S_IDLE
                          : (cur_resp == RESP_DBIDRESP_THEN_COMPDATA)
                            ? S_SEND_COMPDATA_AFTER_WRDATA
                            : S_SEND_COMP_AFTER_WRDATA;
            end
            S_SEND_COMP_AFTER_WRDATA:     if (have_rsp_credit) state_n = S_IDLE;
            S_SEND_COMPDATA_AFTER_WRDATA: if (have_dat_credit && last_dat_beat) state_n = S_IDLE;
            S_SEND_RETRYACK: if (have_rsp_credit) state_n = S_SEND_PCRDGRANT;
            S_SEND_PCRDGRANT: if (have_rsp_credit) state_n = S_IDLE;
            default:                             state_n = S_IDLE;
        endcase
    end

    // ── Drive RX channels based on state ───────────────────────────
    // Note: CHI E.b RSP opcodes (5-bit field in flit):
    //   CompAck             = 5'h02  (RN-F -> HN-F, not us)
    //   RetryAck            = 5'h03
    //   Comp                = 5'h04
    //   CompDBIDResp        = 5'h05
    //   DBIDResp            = 5'h06
    //   PCrdGrant           = 5'h07
    //
    // CHI E.b DAT opcodes (4-bit field):
    //   CompData            = 4'h4
    //   CopyBackWrData      = 4'h2  (RN-F -> HN-F, not us)
    //   NonCopyBackWrData   = 4'h3  (RN-F -> HN-F, not us)
    //
    // Resp (state) field inside CompData carries the post-state for
    // the requester (UC/UD/SC/SD via 3-bit Resp + PassDirty bit).
    logic [`CHIE_RSP_FLIT_RANGE]  rsp_flit;
    logic [`CHIE_DAT_FLIT_RANGE]  dat_flit;
    logic [`CHIE_SNP_FLIT_RANGE]  snp_flit;

    // Build RSP flit: { ..., TGTID=DUT_NID=0, SRCID=HNF_NID, TXNID=captured, OPCODE=Comp }
    // For DBIDResp/CompDBIDResp the DBID field must be populated — the
    // RN-F uses it as the TXNID on its subsequent WriteData beat.
    function automatic logic [`CHIE_RSP_FLIT_RANGE] build_comp(
        input logic [11:0] txnid,
        input logic [4:0]  opcode,
        input logic [2:0]  resp_state,
        input logic [1:0]  resperr = 2'b00
    );
        logic [`CHIE_RSP_FLIT_RANGE] f;
        f                                         = '0;
        f[`CHIE_RSP_FLIT_TGTID_RANGE]            = RNF_NID[CHIE_NID_WIDTH_PARAM-1:0];
        f[`CHIE_RSP_FLIT_SRCID_RANGE]            = HNF_NID_PARAM[CHIE_NID_WIDTH_PARAM-1:0];
        f[`CHIE_RSP_FLIT_TXNID_RANGE]            = txnid;
        f[`CHIE_RSP_FLIT_OPCODE_RANGE]           = opcode;
        f[`CHIE_RSP_FLIT_RESP_RANGE]             = resp_state;
        f[`CHIE_RSP_FLIT_RESPERR_RANGE]          = resperr;
        // Echo TXNID into DBID for write-data flows.  Harmless when
        // unused by non-write responses.
        f[`CHIE_RSP_FLIT_DBID_RANGE]             = txnid;
        return f;
    endfunction

    // Build one DAT flit for CompData.  The number of flits and each
    // flit's DataID follow the request's Size and the DAT bus width (see
    // "DAT beat geometry" above): a full 64 B line takes 2 flits on the
    // 256-bit bus (DataID 0, 2); a <=32 B read or atomic takes 1 flit.
    function automatic logic [`CHIE_DAT_FLIT_RANGE] build_compdata(
        input logic [11:0]                       txnid,
        input logic [2:0]                        resp_state,
        input logic                              pass_dirty,
        input logic [CHIE_DATA_WIDTH_PARAM-1:0]  data,
        input logic [1:0]                        dataid,
        input logic [3:0]                        opcode  = `CHIE_COMPDATA,   // or DataSepResp
        input logic [1:0]                        resperr = 2'b00,
        input logic [1:0]                        ccid    = 2'b00              // request Addr[5:4]
    );
        logic [`CHIE_DAT_FLIT_RANGE] f;
        f                                       = '0;
        f[`CHIE_DAT_FLIT_TGTID_RANGE]          = RNF_NID[CHIE_NID_WIDTH_PARAM-1:0];
        f[`CHIE_DAT_FLIT_SRCID_RANGE]          = HNF_NID_PARAM[CHIE_NID_WIDTH_PARAM-1:0];
        f[`CHIE_DAT_FLIT_HOMENID_RANGE]        = HNF_NID_PARAM[CHIE_NID_WIDTH_PARAM-1:0];
        f[`CHIE_DAT_FLIT_TXNID_RANGE]          = txnid;
        f[`CHIE_DAT_FLIT_DBID_RANGE]           = txnid;
        f[`CHIE_DAT_FLIT_OPCODE_RANGE]         = opcode;
        f[`CHIE_DAT_FLIT_RESP_RANGE]           = resp_state;
        f[`CHIE_DAT_FLIT_RESPERR_RANGE]        = resperr;
        f[`CHIE_DAT_FLIT_DATAID_RANGE]         = dataid;
        // CCID repeats Addr[5:4] of the request (CHI-E 13.10.13); the RN-F
        // picks the requested 32 B half of an instruction fill by it.
        f[`CHIE_DAT_FLIT_CCID_RANGE]           = ccid;
        f[`CHIE_DAT_FLIT_DATA_RANGE]           = data;
        return f;
    endfunction

    // Resp field of a CompData_* directive (CHIE_COMP_RESP_* encoding,
    // {PD, state[1:0]}: UC=010, UD_PD=110, SC=001, SD_PD=111).
    function automatic logic [2:0] compdata_resp(input resp_kind_e k);
        case (k)
            RESP_COMPDATA_UD_PD: return 3'b110;
            RESP_COMPDATA_SC:    return 3'b001;
            RESP_COMPDATA_SD_PD: return 3'b111;
            default:             return 3'b010;   // UC
        endcase
    endfunction

    // ── Hand-built flits (RESP_HOLD) ───────────────────────────────
    // send_rsp_flit / send_dat_flit put one flit on RXRSP / RXDAT and
    // return once it has been driven.  They are sent only while the
    // response FSM is not itself driving (idle, holding, or waiting for
    // write data), so a test can answer RESP_HOLD requests in any order
    // -- e.g. interleave the CompData beats of two transactions.
    // Written at negedge so the always_ff never races the task.
    logic [`CHIE_RSP_FLIT_RANGE] man_rsp_flit;
    logic [`CHIE_DAT_FLIT_RANGE] man_dat_flit;
    int unsigned                 man_rsp_seq = 0, man_dat_seq = 0;   // task side
    int unsigned                 man_rsp_done, man_dat_done;         // always_ff side

    task automatic send_rsp_flit(input logic [`CHIE_RSP_FLIT_RANGE] f);
        @(negedge clk);
        man_rsp_flit = f;
        man_rsp_seq++;
        while (man_rsp_done != man_rsp_seq) @(posedge clk);
    endtask

    task automatic send_dat_flit(input logic [`CHIE_DAT_FLIT_RANGE] f);
        @(negedge clk);
        man_dat_flit = f;
        man_dat_seq++;
        while (man_dat_done != man_dat_seq) @(posedge clk);
    endtask

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            RXRSPFLITV    <= 1'b0;
            RXRSPFLIT     <= '0;
            RXRSPFLITPEND <= 1'b0;
            RXDATFLITV    <= 1'b0;
            RXDATFLIT     <= '0;
            RXDATFLITPEND <= 1'b0;
            man_rsp_done  <= 0;
            man_dat_done  <= 0;
        end
        else begin
            // Defaults each cycle
            RXRSPFLITV    <= 1'b0;
            RXDATFLITV    <= 1'b0;
            RXRSPFLITPEND <= 1'b0;
            RXDATFLITPEND <= 1'b0;

            // Drive FLITV only when we're transitioning out of the
            // send state — i.e. we have credit and the flit will be
            // accepted.  Without this guard, a no-credit cycle silently
            // drops the flit.
            unique case (state)
                S_SEND_COMPDATA: if (have_dat_credit) begin
                    RXDATFLITV <= 1'b1;
                    RXDATFLIT  <= build_compdata(captured_txnid, compdata_resp(cur_resp), 1'b0,
                                                 fetch_line_chunk(captured_line, dat_byte_off,
                                                                  cur_resp_data),
                                                 dat_byte_off[5:4],
                                                 (cur_resp_opt.sep != SEP_NONE) ? `CHIE_DATASEPRESP
                                                                                : `CHIE_COMPDATA,
                                                 cur_resp_opt.resperr,
                                                 captured_off[5:4]);
                end
                S_SEND_RESPSEP: if (have_rsp_credit) begin
                    RXRSPFLITV <= 1'b1;
                    RXRSPFLIT  <= build_comp(captured_txnid, `CHIE_RESPSEPDATA,
                                             compdata_resp(cur_resp), cur_resp_opt.resperr);
                end
                S_SEND_COMP: if (have_rsp_credit) begin
                    logic [2:0] resp_state;
                    unique case (cur_resp)
                        RESP_COMP_UC:    begin resp_state = 3'b010; end
                        RESP_COMP_UD_PD: begin resp_state = 3'b110; end
                        RESP_COMP_SC:    begin resp_state = 3'b001; end
                        RESP_COMP_SD_PD: begin resp_state = 3'b111; end
                        default:             begin resp_state = 3'b000; end
                    endcase
                    RXRSPFLITV <= 1'b1;
                    RXRSPFLIT  <= build_comp(captured_txnid, `CHIE_COMP, resp_state,
                                             cur_resp_opt.resperr);
                end
                S_SEND_DBIDRESP: if (have_rsp_credit) begin
                    RXRSPFLITV <= 1'b1;
                    RXRSPFLIT  <= build_comp(captured_txnid, `CHIE_DBIDRESP, 3'b000);
                end
                S_SEND_COMPDBID: if (have_rsp_credit) begin
                    RXRSPFLITV <= 1'b1;
                    RXRSPFLIT  <= build_comp(captured_txnid, `CHIE_COMPDBIDRESP, 3'b000);
                end
                S_SEND_COMP_AFTER_WRDATA: if (have_rsp_credit) begin
                    RXRSPFLITV <= 1'b1;
                    RXRSPFLIT  <= build_comp(captured_txnid, `CHIE_COMP, 3'b000);
                end
                S_SEND_COMPDATA_AFTER_WRDATA: if (have_dat_credit) begin
                    // AtomicLoad / AtomicSwap: return the old value on DAT,
                    // from Home's copy of the line at the request's offset
                    // (the directive's line image only if Home has never
                    // seen the line), like a read's CompData.  It used to
                    // be the directive image always, which returned a stale
                    // value once the line had been written back (an AMO on
                    // a UD line, unit test atomic_states).
                    RXDATFLITV <= 1'b1;
                    RXDATFLIT  <= build_compdata(captured_txnid, 3'b010, 1'b0,
                                                 fetch_line_chunk(captured_line, dat_byte_off,
                                                                  cur_resp_data),
                                                 dat_byte_off[5:4],
                                                 `CHIE_COMPDATA, 2'b00, captured_off[5:4]);
                end
                S_SEND_RETRYACK: if (have_rsp_credit) begin
                    RXRSPFLITV <= 1'b1;
                    RXRSPFLIT  <= build_comp(captured_txnid, `CHIE_RETRYACK, 3'b000);
                end
                S_SEND_PCRDGRANT: if (have_rsp_credit) begin
                    RXRSPFLITV <= 1'b1;
                    RXRSPFLIT  <= build_comp('b0, `CHIE_PCRDGRANT, 3'b000);
                end
                default: begin    // FSM not driving: hand-built flits may go
                    if (man_rsp_seq != man_rsp_done && rxrsp_crd_left) begin
                        RXRSPFLITV   <= 1'b1;
                        RXRSPFLIT    <= man_rsp_flit;
                        man_rsp_done <= man_rsp_done + 1;
                    end
                    if (man_dat_seq != man_dat_done && rxdat_crd_left) begin
                        RXDATFLITV   <= 1'b1;
                        RXDATFLIT    <= man_dat_flit;
                        man_dat_done <= man_dat_done + 1;
                    end
                end
            endcase
            // Link model, TxDeactivate: nothing above drives (no TxRun).
            if (rsp_lcrd_ret) begin
                RXRSPFLITV <= 1'b1;
                RXRSPFLIT  <= '0;           // RespLCrdReturn
            end
            if (dat_lcrd_ret) begin
                RXDATFLITV <= 1'b1;
                RXDATFLIT  <= '0;           // DataLCrdReturn
            end
        end
    end

    // ── Snoop injection API ────────────────────────────────────────
    // The testbench calls inject_snoop_*(addr) to put a snoop on the
    // RXSNP channel.  Single-slot: the new snoop waits if one is
    // already pending (we expect the DUT's snoop handler to be quick).
    logic        snp_pending;
    logic [`CHIE_SNP_FLIT_RANGE] pending_snp_flit;
    // Inject pulse + flit, set by inject_snoop_* tasks below; consumed
    // by the always_ff that updates snp_pending.  Declared up here so
    // forward references in tasks resolve.
    logic        snp_inject;
    logic [`CHIE_SNP_FLIT_RANGE] snp_inject_flit;

    // Link model, transmitter side (RXLINKACTIVEREQ): TxStop -> TxActivate
    // only from a full stop, when the DUT's TX link is up or a snoop is
    // waiting; back down once neither holds.
    always_ff @(posedge clk or negedge rst_n) begin : link_model_tx
        if (!rst_n)
            rxla_req_q <= 1'b0;
        else if (link_model_en) begin
            if (!TXLINKACTIVEREQ && !snp_pending)
                rxla_req_q <= 1'b0;
            else if (!rxla_req_q && !RXLINKACTIVEACK)
                rxla_req_q <= 1'b1;
        end
    end

    // No initial block for these vars -- Questa flags 'multiply driven'
    // when an initial sets a var that an always_ff later writes.
    // pending_snp_flit is reset inside the always_ff; snp_inject and
    // snp_inject_flit are pure task-set scratch (default X is fine
    // because the always_ff guards on snp_inject == 1).

    function automatic logic [`CHIE_SNP_FLIT_RANGE] build_snp(
        input logic [4:0]  opcode,
        input logic [11:0] txnid,
        input logic [CHIE_SNP_ADDR_WIDTH_PARAM-1:0] addr,
        input logic        rettosrc,
        // Forwarding snoops (Snp*Fwd): the original requester's NodeID
        // and TxnID; the RN-F sends the data straight to it (DCT).
        input logic [CHIE_NID_WIDTH_PARAM-1:0] fwdnid   = '0,
        input logic [11:0]                     fwdtxnid = '0
    );
        logic [`CHIE_SNP_FLIT_RANGE] f;
        f                                         = '0;
        f[`CHIE_SNP_FLIT_SRCID_RANGE]            = HNF_NID_PARAM[CHIE_NID_WIDTH_PARAM-1:0];
        f[`CHIE_SNP_FLIT_TXNID_RANGE]            = txnid;
        f[`CHIE_SNP_FLIT_FWDNID_RANGE]           = fwdnid;
        f[`CHIE_SNP_FLIT_FWDTXNID_RANGE]         = fwdtxnid;
        f[`CHIE_SNP_FLIT_OPCODE_RANGE]           = opcode;
        f[`CHIE_SNP_FLIT_ADDR_RANGE]             = {3'd0, addr[CHIE_SNP_ADDR_WIDTH_PARAM-1:3]};
        // RetToSrc=1 asks the snoopee to return data even when the line
        // is clean, producing SnpRespData_I / SnpRespData_SC (no
        // PassDirty).  Without it the RN-F only sends data when dirty,
        // so the SR_I_D / SR_SC_D response variants never occur.
        f[`CHIE_SNP_FLIT_RETTOSRC_RANGE]         = rettosrc;
        return f;
    endfunction

    // Public snoop-injection tasks.  Opcodes per chie_defines.v:
    //   CHIE_SNPSHARED        = 5'h01
    //   CHIE_SNPCLEAN         = 5'h02
    //   CHIE_SNPUNIQUE        = 5'h07
    //   CHIE_SNPCLEANINVALID  = 5'h09
    //   CHIE_SNPMAKEINVALID   = 5'h0a
    // The previous values (5'h05/08/0F/04) were CHI-spec numbers from
    // memory; this codebase uses its own encoding (see chie_defines.v
    // lines 578-593).  Using wrong opcodes made the L1.5 silently
    // ignore every snoop — no SnpResp ever came back.
    task automatic try_inject_snoop(input logic [4:0]  opcode,
                                    input logic [11:0] txnid,
                                    input logic [CHIE_SNP_ADDR_WIDTH_PARAM-1:0] addr,
                                    input logic        rettosrc = 1'b0,
                                    input logic [CHIE_NID_WIDTH_PARAM-1:0] fwdnid   = '0,
                                    input logic [11:0]                     fwdtxnid = '0);
        int wait_cycles;
        wait_cycles = 0;
        while (snp_pending && wait_cycles < 200) begin
            @(posedge clk);
            wait_cycles++;
        end
        if (snp_pending) begin         // slot still busy; drop this snoop
            $display("[%0t] [HNF] snoop slot busy for %0d cycles, snoop 0x%02h to 0x%010h dropped",
                     $time, wait_cycles, opcode, {addr, 3'b000} & ~40'h3F);
            return;
        end
        snp_inject_flit = build_snp(opcode, txnid, addr, rettosrc, fwdnid, fwdtxnid);
        snp_inject      = 1'b1;
        @(posedge clk);
        snp_inject      = 1'b0;
    endtask

    task automatic inject_snoop_clean       (input logic [CHIE_SNP_ADDR_WIDTH_PARAM-1:0] addr,
                                             input logic rts = 1'b0);
        try_inject_snoop(`CHIE_SNPCLEAN, 12'h1, addr, rts);
    endtask
    task automatic inject_snoop_unique      (input logic [CHIE_SNP_ADDR_WIDTH_PARAM-1:0] addr,
                                             input logic rts = 1'b0);
        try_inject_snoop(`CHIE_SNPUNIQUE, 12'h2, addr, rts);
    endtask
    task automatic inject_snoop_makeinvalid (input logic [CHIE_SNP_ADDR_WIDTH_PARAM-1:0] addr,
                                             input logic rts = 1'b0);
        try_inject_snoop(`CHIE_SNPMAKEINVALID, 12'h3, addr, rts);
    endtask
    task automatic inject_snoop_cleaninvalid(input logic [CHIE_SNP_ADDR_WIDTH_PARAM-1:0] addr,
                                             input logic rts = 1'b0);
        try_inject_snoop(`CHIE_SNPCLEANINVALID, 12'h4, addr, rts);
    endtask
    task automatic inject_snoop_shared      (input logic [CHIE_SNP_ADDR_WIDTH_PARAM-1:0] addr,
                                             input logic rts = 1'b0);
        try_inject_snoop(`CHIE_SNPSHARED, 12'h5, addr, rts);
    endtask

    // The pending snoop may go out: credit, and (rule b) no completion
    // to its line still owed a CompAck / WriteData, nor starting now.
    wire [39:0] pending_snp_line = snp_flit_line(pending_snp_flit);
    logic snp_blocked;
    always_comb
        snp_blocked = snp_order_en &&
                      (owed_on(pending_snp_line) || snp_out_on(pending_snp_line) ||
                       (compl_first_fire && captured_line == pending_snp_line));
    wire snp_fire = snp_pending && have_snp_credit && !snp_blocked;

    // ── Ordering tables ────────────────────────────────────────────
    always_ff @(posedge clk or negedge rst_n) begin : order_tables
        if (!rst_n) begin
            for (int i = 0; i < SNPT_N; i++) snpt_v[i] <= 1'b0;
            for (int i = 0; i < OWET_N; i++) owet_v[i] <= 1'b0;
        end
        else begin
            automatic logic [4:0]  rsp_op = TXRSPFLIT[`CHIE_RSP_FLIT_OPCODE_RANGE];
            automatic logic [11:0] rsp_id = TXRSPFLIT[`CHIE_RSP_FLIT_TXNID_RANGE];
            automatic logic [3:0]  dat_op = TXDATFLIT[`CHIE_DAT_FLIT_OPCODE_RANGE];
            automatic logic [11:0] dat_id = TXDATFLIT[`CHIE_DAT_FLIT_TXNID_RANGE];
            automatic bit snp_rsp  = TXRSPFLITV && (rsp_op == `CHIE_SNPRESP ||
                                                    rsp_op == `CHIE_SNPRESPFWDED);
            automatic bit snp_dat  = TXDATFLITV && (dat_op == `CHIE_SNPRESPDATA ||
                                                    dat_op == `CHIE_SNPRESPDATAPTL ||
                                                    dat_op == `CHIE_SNPRESPDATAFWDED);
            automatic bit compack  = TXRSPFLITV && rsp_op == `CHIE_COMPACK;
            automatic bit wrdata   = TXDATFLITV && (dat_op == `CHIE_COPYBACKWRDATA ||
                                                    dat_op == `CHIE_NONCOPYBACKWRDATA);
            automatic bit done     = 1'b0;

            // Snoop answered: SnpResp* frees it at once, SnpRespData*
            // after its last beat.  Oldest entry with the TxnID first.
            for (int i = 0; i < SNPT_N; i++) begin
                if (!done && snpt_v[i] && snp_rsp && snpt_txnid[i] == rsp_id) begin
                    snpt_v[i] <= 1'b0;
                    if (order_trace) $display("[%0t] [HNF_ORDER] snoop 0x%03h line 0x%010h answered (SnpResp)",
                                              $time, rsp_id, snpt_line[i]);
                    done = 1'b1;
                end
            end
            done = 1'b0;
            for (int i = 0; i < SNPT_N; i++) begin
                if (!done && snpt_v[i] && snp_dat && snpt_txnid[i] == dat_id) begin
                    if (snpt_beats[i] + 1 >= LINE_BEATS) begin
                        snpt_v[i] <= 1'b0;
                        if (order_trace) $display("[%0t] [HNF_ORDER] snoop 0x%03h line 0x%010h answered (SnpRespData)",
                                                  $time, dat_id, snpt_line[i]);
                    end
                    else                                 snpt_beats[i] <= snpt_beats[i] + 1;
                    done = 1'b1;
                end
            end
            // Snoop on the wire (not a SnpLCrdReturn).
            if (RXSNPFLITV && !snp_flit_is_lcrdret) begin
                done = 1'b0;
                for (int i = 0; i < SNPT_N; i++) begin
                    if (!done && !snpt_v[i]) begin
                        snpt_v[i]     <= 1'b1;
                        snpt_txnid[i] <= RXSNPFLIT[`CHIE_SNP_FLIT_TXNID_RANGE];
                        snpt_line[i]  <= snp_flit_line(RXSNPFLIT);
                        snpt_beats[i] <= '0;
                        done = 1'b1;
                        if (order_trace) $display("[%0t] [HNF_ORDER] snoop 0x%03h line 0x%010h sent",
                                                  $time, RXSNPFLIT[`CHIE_SNP_FLIT_TXNID_RANGE], snp_flit_line(RXSNPFLIT));
                    end
                end
                if (!done) $error("[HNF] snoop ordering table full (%0d snoops outstanding)", SNPT_N);
            end

            // CompAck / WriteData owed after a completion.
            for (int i = 0; i < OWET_N; i++) begin
                if (owet_v[i]) begin
                    automatic logic       ack = owet_ack[i];
                    automatic logic [2:0] wr  = owet_wr[i];
                    if (compack && owet_dbid[i] == rsp_id) ack = 1'b0;
                    if (wrdata  && owet_dbid[i] == dat_id && wr != 0) wr = wr - 1;
                    owet_ack[i] <= ack;
                    owet_wr[i]  <= wr;
                    if (!ack && wr == 0) begin
                        owet_v[i] <= 1'b0;
                        if (order_trace) $display("[%0t] [HNF_ORDER] completion 0x%03h line 0x%010h: CompAck/WriteData received",
                                                  $time, owet_dbid[i], owet_line[i]);
                    end
                end
            end
            if (compl_first_fire &&
                (captured_expcompack || state == S_SEND_COMPDBID)) begin
                done = 1'b0;
                for (int i = 0; i < OWET_N; i++) begin
                    if (!done && !owet_v[i]) begin
                        owet_v[i]    <= 1'b1;
                        owet_dbid[i] <= captured_txnid;
                        owet_line[i] <= captured_line;
                        owet_ack[i]  <= captured_expcompack;
                        owet_wr[i]   <= (state == S_SEND_COMPDBID) ? 3'(dat_beats) : 3'd0;
                        done = 1'b1;
                        if (order_trace) $display("[%0t] [HNF_ORDER] completion 0x%03h op 0x%02h line 0x%010h sent, owes CompAck=%0b WriteData beats=%0d",
                                                  $time, captured_txnid, captured_opcode, captured_line, captured_expcompack,
                                                  (state == S_SEND_COMPDBID) ? dat_beats : 0);
                    end
                end
                if (!done) $error("[HNF] completion ordering table full (%0d owed)", OWET_N);
            end
        end
    end

    // Watchdogs: a hold that does not end is a protocol deadlock.
    int unsigned compl_hold_cyc, snp_hold_cyc;
    always @(posedge clk) if (rst_n && order_trace) begin
        if (req_push)
            $display("[%0t] [HNF_ORDER] REQ queued: txnid 0x%03h op 0x%02h (queue %0d)", $time,
                     TXREQFLIT[`CHIE_REQ_FLIT_TXNID_RANGE], TXREQFLIT[`CHIE_REQ_FLIT_OPCODE_RANGE], reqq_cnt);
        if (resp_start)
            $display("[%0t] [HNF_ORDER] REQ taken: txnid 0x%03h op 0x%02h line 0x%010h, %s directive %s", $time,
                     reqq[reqq_rd].txnid, reqq[reqq_rd].opcode, reqq[reqq_rd].line,
                     reqq[reqq_rd].dir_v ? "pre-armed" : "head", start_resp.name());
        if (compl_hold && compl_hold_cyc == 0)
            $display("[%0t] [HNF_ORDER] completion 0x%03h line 0x%010h held: snoop outstanding",
                     $time, captured_txnid, captured_line);
        if (snp_pending && have_snp_credit && snp_blocked && snp_hold_cyc == 0)
            $display("[%0t] [HNF_ORDER] snoop to line 0x%010h held: %s", $time, pending_snp_line,
                     snp_out_on(pending_snp_line) ? "earlier snoop to the line unanswered"
                                                  : "completion still owed CompAck/WriteData");
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            compl_hold_cyc <= 0;
            snp_hold_cyc   <= 0;
        end
        else begin
            compl_hold_cyc <= compl_hold ? compl_hold_cyc + 1 : 0;
            snp_hold_cyc   <= (snp_pending && have_snp_credit && snp_blocked) ? snp_hold_cyc + 1 : 0;
            if (compl_hold_cyc == ORDER_HOLD_LIMIT)
                $error("[HNF] completion for TxnID 0x%03h (line 0x%010h) held %0d cycles: the RN-F has not answered the snoop to that line",
                       captured_txnid, captured_line, ORDER_HOLD_LIMIT);
            if (snp_hold_cyc == ORDER_HOLD_LIMIT)
                $error("[HNF] snoop to line 0x%010h held %0d cycles: %s", pending_snp_line, ORDER_HOLD_LIMIT,
                       snp_out_on(pending_snp_line) ? "the previous snoop to that line was never answered"
                                                    : "CompAck / WriteData for an earlier completion to that line never arrived");
        end
    end

    // Drive RXSNP channel from pending slot.
    // snp_pending is updated *only* by the always_ff below; the
    // inject_snoop_* tasks set snp_inject + snp_inject_flit (declared
    // up by pending_snp_flit) which the FF consumes.
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            RXSNPFLITV       <= 1'b0;
            RXSNPFLIT        <= '0;
            RXSNPFLITPEND    <= 1'b0;
            snp_pending      <= 1'b0;
            pending_snp_flit <= '0;
        end
        else begin
            // Latch a new snoop if the inject pulse is set and slot is free
            if (snp_inject && !snp_pending) begin
                snp_pending      <= 1'b1;
                pending_snp_flit <= snp_inject_flit;
            end
            // Clear once the snoop flit has actually been driven (i.e.
            // we had credit and the DUT consumed one).  The old
            // condition (RXSNPLCRDV) waited for the DUT to *return* a
            // credit, which only happens after the snoop is processed
            // — so snp_pending stayed high for many cycles and the
            // trace looked like the same snoop firing every cycle.
            else if (snp_fire) begin
                snp_pending <= 1'b0;
            end
            RXSNPFLITV    <= snp_fire || snp_lcrd_ret;
            RXSNPFLIT     <= snp_lcrd_ret ? '0 : pending_snp_flit;   // SnpLCrdReturn
            RXSNPFLITPEND <= 1'b0;
        end
    end

endmodule
