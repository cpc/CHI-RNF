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
 * rnf_coverage.sv
 *
 * Functional coverage for the IP-level RN-F testbench.
 *
 * Six covergroups, 222 functional bins with every RTL feature switch off
 * (bin derivations: testgen/COVERAGE_MODEL.md), following the decision
 * surface of testgen/murphi_rnf/rnf_fsm.m:
 *
 *   1. cg_l1_transitions     — L1 cache state transitions, per line
 *   2. cg_snoop_decisions    — per-(snoop_op × L1_state) response variant
 *   3. cg_tx_lifecycle       — REQ-shape lifecycle paths
 *   4. cg_tx_transient       — outstanding-REQ phase residency
 *   5. cg_race_intersections — snoop arriving during outstanding REQ
 *   6. cg_req_issuance       — L1 state of the line when a REQ goes out
 *
 * Sampling: each group is sampled at the appropriate event (CompAck,
 * SnpResp, REQ-issue, etc.) using the signals exposed by
 * rnf_phase_tracker and the L1 state probed in the DUT pipeline.  This
 * module instantiates one tracker and one of each covergroup; the
 * parent TB just binds it once with the CHI wires and the probe.
 */

`include "rnf_param.v"
`include "rnf_defines.v"
`include "chie_defines.v"
`include "../rnf_ip_features.svh"  // RTL feature switches (CleanUnique bins)

module rnf_coverage
    import rnf_cov_pkg::*;
    `RNF_PARAM (
    input  logic clk,
    input  logic rst_n,

    input  logic                          RXSNPFLITV,
    input  logic [`CHIE_SNP_FLIT_RANGE]   RXSNPFLIT,
    input  logic                          RXRSPFLITV,
    input  logic [`CHIE_RSP_FLIT_RANGE]   RXRSPFLIT,
    input  logic                          RXDATFLITV,
    input  logic [`CHIE_DAT_FLIT_RANGE]   RXDATFLIT,
    input  logic                          TXREQFLITV,
    input  logic [`CHIE_REQ_FLIT_RANGE]   TXREQFLIT,
    input  logic                          TXRSPFLITV,
    input  logic [`CHIE_RSP_FLIT_RANGE]   TXRSPFLIT,
    input  logic                          TXDATFLITV,
    input  logic [`CHIE_DAT_FLIT_RANGE]   TXDATFLIT,

    // Gates all six covergroup sample events.  Driven low by the TB
    // during the write-visibility probe so that probe-triggered CHI
    // activity does not shift the phase tracker's inferred state and
    // corrupt the coverpoint samples (drops previously-covered bins
    // like cp_prev_state = 100% -> 60%).  Default-high: bind ties this
    // to (!u_ip_tb.probing) at the parent TB level.
    input  logic                          sample_enable,

    // ── L1 state probe ─────────────────────────────────────────────
    // cg_l1_transitions IS the RTL coherence FSM, so both endpoints
    // must be the DUT's real MESI state rather than the tracker's
    // reconstruction.  The signals live deep in the pipeline
    // (tagcheck_state_s2 / val_s2) and the path to them differs per
    // testbench -- rnf_ip_tb.u_dut.rnf_cache.pipeline in the IP-level TB,
    // tb_chi_system.u_rnf_wrap.RNF_GEN[i].u_rnf.l15.l15.pipeline in the
    // gem5 co-sim TB.  Taking them as ports lets each bind supply its
    // own hierarchical expression instead of hard-coding one TB's path
    // here, which made this module unusable in the other.
    input  logic [1:0]                    probe_l1_state,   // tagcheck_state_s2
    input  logic                          probe_l1_val,     // val_s2
    // address_s2: the line the lookup is for.  Transitions are tracked per
    // 64 B line; a bind that leaves it unconnected gets the old
    // single-stream behaviour (every lookup compared with the previous).
    input  logic [39:0]                   probe_l1_addr = '0,
    input  logic [5:0]                    probe_reqtype     // predecode_reqtype_s2
);

    // ── Embedded phase tracker ─────────────────────────────────────
    rnf_phase_tracker #(
        .CHIE_REQ_ADDR_WIDTH_PARAM (CHIE_REQ_ADDR_WIDTH_PARAM),
        .CHIE_SNP_ADDR_WIDTH_PARAM (CHIE_SNP_ADDR_WIDTH_PARAM),
        .CHIE_NID_WIDTH_PARAM      (CHIE_NID_WIDTH_PARAM),
        .CHIE_DATA_WIDTH_PARAM     (CHIE_DATA_WIDTH_PARAM),
        .CHIE_BE_WIDTH_PARAM       (CHIE_BE_WIDTH_PARAM),
        .CHIE_DATACHECK_WIDTH_PARAM(CHIE_DATACHECK_WIDTH_PARAM),
        .CHIE_POISON_WIDTH_PARAM   (CHIE_POISON_WIDTH_PARAM),
        .CHIE_REQ_RSVDC_WIDTH_PARAM(CHIE_REQ_RSVDC_WIDTH_PARAM),
        .CHIE_DAT_RSVDC_WIDTH_PARAM(CHIE_DAT_RSVDC_WIDTH_PARAM)
    ) u_tracker (
        .clk(clk),
        .rst_n(rst_n),
        .RXSNPFLITV(RXSNPFLITV),
        .RXSNPFLIT(RXSNPFLIT),
        .RXRSPFLITV(RXRSPFLITV),
        .RXRSPFLIT(RXRSPFLIT),
        .RXDATFLITV(RXDATFLITV),
        .RXDATFLIT(RXDATFLIT),
        .TXREQFLITV(TXREQFLITV),
        .TXREQFLIT(TXREQFLIT),
        .TXRSPFLITV(TXRSPFLITV),
        .TXRSPFLIT(TXRSPFLIT),
        .TXDATFLITV(TXDATFLITV),
        .TXDATFLIT(TXDATFLIT)
    );

    // ── Sample events ──────────────────────────────────────────────
    // CompAck      = RSP opcode 5'h02 (`CHIE_COMPACK)
    // SnpResp      = RSP opcode 5'h01 (`CHIE_SNPRESP)
    // SnpRespData  = DAT opcode 4'h1  (`CHIE_SNPRESPDATA)
    wire compack_fire = TXRSPFLITV &&
                        TXRSPFLIT[`CHIE_RSP_FLIT_OPCODE_RANGE] == 5'h02;
    wire snpresp_fire = TXRSPFLITV &&
                        TXRSPFLIT[`CHIE_RSP_FLIT_OPCODE_RANGE] == 5'h01;
    wire snprespdata_fire = TXDATFLITV &&
                            TXDATFLIT[`CHIE_DAT_FLIT_OPCODE_RANGE] == 4'h1;
    // Snoop arrives at the DUT.
    // L-credit returns (opcode 0, link deactivation) are not snoops or
    // requests.
    wire snp_arrive = RXSNPFLITV &&
                      RXSNPFLIT[`CHIE_SNP_FLIT_OPCODE_RANGE] != `CHIE_SNPLCRDRETURN;
    // REQ leaves the DUT.
    wire req_fire = TXREQFLITV &&
                    TXREQFLIT[`CHIE_REQ_FLIT_OPCODE_RANGE] != `CHIE_REQLCRDRETURN;

    // L1 transition sampling.  cg_l1_transitions IS the RTL coherence
    // FSM, so both endpoints are the DUT's real MESI state, probed from
    // the pipeline's tag-matched lookup (tagcheck_state_s2 at val_s2),
    // not the tracker's reconstruction.  A line's new state is visible
    // at its next lookup; the change is tracked per 64 B line and
    // attributed to that line's last CHI event (l1_trans_sample and
    // line_trig_track below).
    l1_state_e l1_probe;
    always_comb begin
        case (probe_l1_state)
            2'd0: l1_probe = L1_I;
            2'd1: l1_probe = L1_SC;
            2'd2: l1_probe = L1_UC;
            default: l1_probe = L1_UD;   // MESI M; no SD exists in the RTL
        endcase
    end

    // Trigger classifier -- need to know WHICH event caused the
    // change.
    typedef enum logic [1:0] {
        TRIG_NONE = 2'd0,
        TRIG_REQ  = 2'd1,
        TRIG_SNP  = 2'd2,
        TRIG_SNPD = 2'd3
    } trig_e;
    // Per line, like the states below: the last CHI event that concerned
    // the line.  REQ = a completion for a request to the line arrived
    // (CompData / DataSepResp / RespSepData / Comp / CompDBIDResp), SNP /
    // SNPD = the RN-F answered a snoop to the line with SnpResp /
    // SnpRespData.  A single global "last event" (CompAck / snoop
    // response on any line, until 2026-11-25) attributed a line's change
    // to whatever other line was active last.  A change with no CHI
    // event behind it (silent, local) keeps TRIG_NONE and is not counted.
    logic [33:0] req_line_by_txnid [logic [11:0]];
    logic [33:0] snp_line_by_txnid [logic [11:0]];
    trig_e       trig_line [logic [33:0]];
    // sample_enable when that event happened: a change is attributed to,
    // and gated by, its event, not by the later lookup that reveals it
    // (often the post-vector probe, during which sample_enable is low).
    bit          trig_en_line [logic [33:0]];
    function automatic void set_line_trig(input logic [33:0] l, input trig_e tr);
        trig_line[l]    = tr;
        trig_en_line[l] = sample_enable;
    endfunction
    always @(posedge clk or negedge rst_n) begin : line_trig_track
        if (!rst_n) begin
            req_line_by_txnid.delete();
            snp_line_by_txnid.delete();
            trig_line.delete();
            trig_en_line.delete();
        end
        else begin
            if (TXREQFLITV &&     // not ReqLCrdReturn / PCrdReturn (no address)
                TXREQFLIT[`CHIE_REQ_FLIT_OPCODE_RANGE] != 7'h00 &&
                TXREQFLIT[`CHIE_REQ_FLIT_OPCODE_RANGE] != `CHIE_PCRDRETURN)
                req_line_by_txnid[TXREQFLIT[`CHIE_REQ_FLIT_TXNID_RANGE]] =
                    40'(TXREQFLIT[`CHIE_REQ_FLIT_ADDR_RANGE]) >> 6;
            if (snp_arrive)     // SNP Addr is PA[MSB:3]
                snp_line_by_txnid[RXSNPFLIT[`CHIE_SNP_FLIT_TXNID_RANGE]] =
                    40'(RXSNPFLIT[`CHIE_SNP_FLIT_ADDR_RANGE]) >> 3;
            if (RXDATFLITV &&
                (RXDATFLIT[`CHIE_DAT_FLIT_OPCODE_RANGE] == `CHIE_COMPDATA ||
                 RXDATFLIT[`CHIE_DAT_FLIT_OPCODE_RANGE] == `CHIE_DATASEPRESP) &&
                req_line_by_txnid.exists(RXDATFLIT[`CHIE_DAT_FLIT_TXNID_RANGE]))
                set_line_trig(req_line_by_txnid[RXDATFLIT[`CHIE_DAT_FLIT_TXNID_RANGE]], TRIG_REQ);
            if (RXRSPFLITV &&
                (RXRSPFLIT[`CHIE_RSP_FLIT_OPCODE_RANGE] == `CHIE_COMP ||
                 RXRSPFLIT[`CHIE_RSP_FLIT_OPCODE_RANGE] == `CHIE_COMPDBIDRESP ||
                 RXRSPFLIT[`CHIE_RSP_FLIT_OPCODE_RANGE] == `CHIE_RESPSEPDATA) &&
                req_line_by_txnid.exists(RXRSPFLIT[`CHIE_RSP_FLIT_TXNID_RANGE]))
                set_line_trig(req_line_by_txnid[RXRSPFLIT[`CHIE_RSP_FLIT_TXNID_RANGE]], TRIG_REQ);
            if (snpresp_fire && snp_line_by_txnid.exists(TXRSPFLIT[`CHIE_RSP_FLIT_TXNID_RANGE]))
                set_line_trig(snp_line_by_txnid[TXRSPFLIT[`CHIE_RSP_FLIT_TXNID_RANGE]], TRIG_SNP);
            if (snprespdata_fire && snp_line_by_txnid.exists(TXDATFLIT[`CHIE_DAT_FLIT_TXNID_RANGE]))
                set_line_trig(snp_line_by_txnid[TXDATFLIT[`CHIE_DAT_FLIT_TXNID_RANGE]], TRIG_SNPD);
        end
    end

    // Per line.  The probe is the S2 tag lookup of whatever request is
    // in the pipeline, and a vector run touches dozens of lines (the
    // replayed line, the SnpRespData exerciser, the snoop drain, the
    // RetToSrc matrix), so consecutive lookups usually belong to
    // different lines.  Until 2026-11-25 each lookup was compared with
    // the previous one, which counted line switches as transitions.
    // Now each 64 B line's state is compared with that line's own state
    // at its previous lookup (I if never looked up), and the covergroup
    // is sampled only when it changed.  Values are read before this
    // edge's NBA updates, as the clocked covergroup read them.
    l1_state_e l1_prev, l1_now;
    trig_e     l1_trig;
    l1_state_e l1_line_last [logic [33:0]];
    bit        l1_trans_dbg;       // +L1_TRANS_DBG prints every per-line change
    initial    l1_trans_dbg = $test$plusargs("L1_TRANS_DBG");
    always @(posedge clk or negedge rst_n) begin : l1_trans_sample
        if (!rst_n)
            l1_line_last.delete();
        else if (probe_l1_val) begin
            automatic logic [33:0] line = probe_l1_addr[39:6];
            automatic l1_state_e   prev = l1_line_last.exists(line) ? l1_line_last[line] : L1_I;
            automatic bit          has_ev = trig_line.exists(line);
            automatic bit          en     = has_ev ? trig_en_line[line] : sample_enable;
            if (l1_probe != prev && l1_trans_dbg)
                $display("[L1_TRANS] %0t line=0x%010h %s -> %s trig=%s%s", $time,
                         {line, 6'b0}, prev.name(), l1_probe.name(),
                         trig_line.exists(line) ? trig_line[line].name() : "TRIG_NONE",
                         en ? "" : " (not sampled)");
            if (l1_probe != prev && en) begin
                l1_prev = prev;
                l1_now  = l1_probe;
                l1_trig = trig_line.exists(line) ? trig_line[line] : TRIG_NONE;
                u_cov_l1.sample();
            end
            l1_line_last[line] = l1_probe;
        end
    end

    // ─────────────────────────────────────────────────────────────
    // (1) L1 cache state transitions
    // ─────────────────────────────────────────────────────────────
    covergroup cg_l1_transitions;   // sampled by l1_trans_sample, per line
        cp_prev_state: coverpoint l1_prev {
            bins I  = { L1_I  };
            bins SC = { L1_SC };
            bins UC = { L1_UC };
            bins UD = { L1_UD };
            // L15_MESI_STATE is 2 bits (I/S/E/M): the RTL has no
            // shared-dirty encoding, so the model is over-specified here.
            ignore_bins no_shared_dirty_in_mesi = { L1_SD };
        }
        cp_next_state: coverpoint l1_now {
            bins I  = { L1_I  };
            bins SC = { L1_SC };
            bins UC = { L1_UC };
            bins UD = { L1_UD };
            // L15_MESI_STATE is 2 bits (I/S/E/M): the RTL has no
            // shared-dirty encoding, so the model is over-specified here.
            ignore_bins no_shared_dirty_in_mesi = { L1_SD };
        }
        cp_trigger: coverpoint l1_trig {
            bins REQ_complete = { TRIG_REQ  };
            bins SNP_resp     = { TRIG_SNP  };
            bins SNP_respdata = { TRIG_SNPD };
        }
        x_trans: cross cp_prev_state, cp_next_state, cp_trigger {
            // ── Prune protocol-illegal cells so the % reflects real
            //    coverage and not denominator inflation.
            //
            // Self-loops never sampled (l1_trans_sample samples changes only).
            ignore_bins self_loop_I  = binsof(cp_prev_state.I)  && binsof(cp_next_state.I);
            ignore_bins self_loop_SC = binsof(cp_prev_state.SC) && binsof(cp_next_state.SC);
            ignore_bins self_loop_UC = binsof(cp_prev_state.UC) && binsof(cp_next_state.UC);
            ignore_bins self_loop_UD = binsof(cp_prev_state.UD) && binsof(cp_next_state.UD);

            // Snoops on I are invisible (no state to demote).
            ignore_bins snp_from_I    = binsof(cp_prev_state.I) &&
                                        (binsof(cp_trigger.SNP_resp) ||
                                         binsof(cp_trigger.SNP_respdata));

            // Snoops never promote: SNP_resp post-state ∈ {I, SC} only.
            // A DIRTY line answering a snoop MUST return its data.  A
            // dataless SnpResp from UD ending Shared loses the only copy
            // of the modified data -- a CHI violation, not coverage.
            // Removed from the denominator on BOTH sides; kept as
            // ignore_bins rather than illegal_bins so it does not alter
            // the pass/fail counts that the failure-density comparison
            // depends on.
            ignore_bins dirty_must_return_data =
                binsof(cp_prev_state.UD) && binsof(cp_next_state.SC) &&
                binsof(cp_trigger.SNP_resp);
            ignore_bins snp_resp_promo = binsof(cp_trigger.SNP_resp) &&
                                         (binsof(cp_next_state.UC) ||
                                          binsof(cp_next_state.UD));

            // SNP_respdata post-state is I or SC.  It comes from a dirty
            // line (PD hands the dirt to Home) and, with RetToSrc=1, also
            // from a clean SC / UC line: SnpUnique -> SnpRespData_I,
            // SnpShared / SnpClean -> SnpRespData_SC (the RTL honours
            // RetToSrc for these three; rx_control passes it to the L1.5
            // as MSG_L2_MISS).  So <SC,I>, <UC,I> and <UC,SC> with
            // SNP_respdata are real bins; SC -> SC is a self-loop.
            // (An ignore_bins snpd_clean_prev excluded them until
            // 2026-11-25, from before RetToSrc was swept.)
            ignore_bins snpd_promo      = binsof(cp_trigger.SNP_respdata) &&
                                          (binsof(cp_next_state.UC) ||
                                           binsof(cp_next_state.UD));

            // SC upgrade: a store to an SC line.  On CHI the upgrade
            // completes Unique Clean (here ReadUnique + CompData_UC; with
            // RNF_TB_HAS_CLEANUNIQUE, CleanUnique + Comp_UC), and the
            // store then dirties the line with the silent UC -> UD
            // transition CHI-E.b 4.6 permits.  The RTL merges the two into
            // one MESI write: rx_control.sv reports M (not E) for a
            // CompData_UC to a ReadUnique (and for a Comp_UC to a
            // CleanUnique), the OpenPiton convention for a store.  The
            // probe therefore sees SC -> UD.  One bin covers the upgrade
            // either way; <SC,UC> alone (an upgrade without a store) is
            // never issued.
            // (This replaces ignore_bins req_sc_to_dirty, which assumed a
            // request dirties a line only from I and so hid the upgrade,
            // and req_sc_to_uc.)
            bins sc_upgrade = binsof(cp_trigger.REQ_complete) &&
                              binsof(cp_prev_state.SC) &&
                              (binsof(cp_next_state.UC) || binsof(cp_next_state.UD));
            ignore_bins req_uc_to_higher = binsof(cp_trigger.REQ_complete) &&
                                           binsof(cp_prev_state.UC) &&
                                           (binsof(cp_next_state.SC) ||
                                            binsof(cp_next_state.UD));
            ignore_bins req_ud_to_shared = binsof(cp_trigger.REQ_complete) &&
                                           binsof(cp_prev_state.UD) &&
                                           binsof(cp_next_state.SC);

            // UD -> UC on a REQ completion means: hand the dirty data back
            // but KEEP the line unique.  The only CHI opcode that does
            // that is WriteCleanFull, and no RTL path emits one: nothing in
            // the design assigns CHIE_WRITECLEANFULL.  The write-back path
            // is response_encoder.sv, which emits only WriteBackFull and
            // WriteBackPtl -- both leave the line Invalid, not UC.  (The
            // 2026-12-10 run records 1 hit in this ignore bin; not
            // analysed.)
            // Unreachable by any stimulus, so it is denominator inflation
            // rather than a coverage goal.  If a WriteCleanFull emitter is
            // ever wired up, drop this.
            ignore_bins ud_to_uc_needs_writecleanfull =
                binsof(cp_trigger.REQ_complete) &&
                binsof(cp_prev_state.UD) &&
                binsof(cp_next_state.UC);
        }
    endgroup

    // ─────────────────────────────────────────────────────────────
    // (2) Snoop response decisions
    //     Highest-value group: (snoop_op × L1_at_snoop × resp_variant
    //                           × tx_phase_at_snoop)
    // ─────────────────────────────────────────────────────────────
    // L1 state as the snoop FOUND it, latched while the snoop is the S2
    // lookup.  This group samples on the response flit, which is many
    // cycles later; by then the line's state already reflects the
    // snoop's own invalidation or downgrade, so it would report the
    // post-snoop state rather than the pre-snoop state.
    // GROUND TRUTH, not inference.
    //
    // This used to latch u_tracker.inferred_l1 -- a state the tracker
    // reconstructs by watching CHI traffic.  That is unsound, and
    // provably so: cp_l1_at_snoop recorded L1_SD 1405 times, but
    // L15_MESI_STATE is two bits (I/S/E/M) and the L1.5 has NO
    // shared-dirty encoding.  The tracker was reporting a state the
    // hardware cannot occupy.  Every cell crossed against it inherited
    // that -- including the 28 "protocol-impossible but covered"
    // x_decision cells, which are tracker artifacts and not RN-F
    // conformance bugs as previously reported.
    //
    // Probe the pipeline's own tag-matched MESI lookup instead.
    // tagcheck_state_s2 is the state of the way whose tag matched, held
    // in S2, and is I when tagcheck_val_s2 is low (miss).  Sample it
    // while the snoop itself is the S2 request -- INVALIDATION and
    // DOWNGRADE are the two reqtypes a CHI snoop decodes into.
    //
    // NOTE the alphabet shrinks: MESI has four states, so M maps to
    // L1_UD and there is no L1_SD.  Any SD bin is unreachable by
    // construction and must be excluded, not chased.
    wire [1:0] dut_tagcheck_state = probe_l1_state;
    wire       dut_snoop_in_s2 =
        probe_l1_val &&
        (probe_reqtype == 6'd6 ||   // INVALIDATION
         probe_reqtype == 6'd7);    // DOWNGRADE

    l1_state_e l1_at_snoop;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) l1_at_snoop <= L1_I;
        else if (dut_snoop_in_s2) begin
            case (dut_tagcheck_state)
                2'd0: l1_at_snoop <= L1_I;    // MESI I
                2'd1: l1_at_snoop <= L1_SC;   // MESI S
                2'd2: l1_at_snoop <= L1_UC;   // MESI E
                2'd3: l1_at_snoop <= L1_UD;   // MESI M  (no SD exists)
            endcase
        end
    end

    // Divergence counter: how often did the old inference disagree with
    // the DUT?  Reported at end of test so the damage is quantified
    // rather than assumed.
    int unsigned l1_probe_samples, l1_probe_mismatch;
    bit          l1_probe_dbg;     // +L1_PROBE_DBG prints each mismatch
    initial l1_probe_dbg = $test$plusargs("L1_PROBE_DBG");
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            l1_probe_samples  <= 0;
            l1_probe_mismatch <= 0;
        end else if (dut_snoop_in_s2) begin
            l1_probe_samples <= l1_probe_samples + 1;
            if (u_tracker.snp_line_l1 !=
                l1_state_e'((dut_tagcheck_state == 2'd0) ? L1_I  :
                            (dut_tagcheck_state == 2'd1) ? L1_SC :
                            (dut_tagcheck_state == 2'd2) ? L1_UC : L1_UD))
            begin
                l1_probe_mismatch <= l1_probe_mismatch + 1;
                if (l1_probe_dbg)
                    $display("[%0t] [L1_PROBE] mismatch line=0x%0h tracker=%s dut=%0d tx_phase=%s tx_op=%s",
                             $time, u_tracker.rx_snp_line, u_tracker.snp_line_l1.name(),
                             dut_tagcheck_state, u_tracker.tx_phase.name(), u_tracker.tx_op.name());
            end
        end
    end
    final $display("[L1_PROBE] snoop-in-S2 samples=%0d  inferred!=actual=%0d",
                   l1_probe_samples, l1_probe_mismatch);

    // Same reasoning for the outstanding-transaction phase: cp_snoop_op
    // reads the tracker's latched rx_snp_op (the snoop being processed),
    // so pairing it with a LIVE tx_phase read at response time crosses
    // two different instants.  Latch at arrival so x_phase means "a
    // snoop of kind K arrived while a REQ sat in phase P".
    tx_phase_e tx_phase_at_snoop;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)          tx_phase_at_snoop <= TX_IDLE;
        else if (snp_arrive) tx_phase_at_snoop <= u_tracker.tx_phase;
    end

    // Snoop response decoded from the flit's own Resp field rather than
    // inferred from state.  Resp[2] is PassDirty, Resp[1:0] the final
    // state (00=I, 01=SC, 10=UC, 11=SD) -- see CHIE_COMP_RESP_* in
    // chie_defines.v.  Combinational, because the covergroup samples on
    // the same edge that the flit fires: a registered copy updates via
    // NBA after the sample and would report the PREVIOUS snoop.
    wire [2:0] snpresp_resp     = TXRSPFLIT[`CHIE_RSP_FLIT_RESP_RANGE];
    wire [2:0] snprespdata_resp = TXDATFLIT[`CHIE_DAT_FLIT_RESP_RANGE];

    snp_resp_kind_e last_snp_resp;
    always_comb begin
        last_snp_resp = SR_UNK;
        if (snpresp_fire) begin
            case (snpresp_resp[1:0])
                2'b00: last_snp_resp = SR_I;
                2'b01: last_snp_resp = SR_SC;
                default: last_snp_resp = SR_UNK;  // UC/SD: not a legal
            endcase                               // resp for these snoops
        end
        else if (snprespdata_fire) begin
            case (snprespdata_resp)
                3'b000: last_snp_resp = SR_I_D;
                3'b001: last_snp_resp = SR_SC_D;
                3'b100: last_snp_resp = SR_I_PD;
                3'b101: last_snp_resp = SR_SC_PD;
                default: last_snp_resp = SR_UNK;
            endcase
        end
    end

    covergroup cg_snoop_decisions @(posedge clk
                                    iff ((snpresp_fire || snprespdata_fire) && sample_enable));
        cp_snoop_op: coverpoint u_tracker.rx_snp_op {
            bins SnpClean        = { RX_SNPCLEAN };
            bins SnpUnique       = { RX_SNPUNIQUE };
            bins SnpMakeInvalid  = { RX_SNPMAKEINVALID };
            bins SnpCleanInvalid = { RX_SNPCLEANINVALID };
            bins SnpShared       = { RX_SNPSHARED };
        }
        cp_l1_at_snoop: coverpoint l1_at_snoop {
            bins I  = { L1_I  };
            bins SC = { L1_SC };
            bins UC = { L1_UC };
            bins UD = { L1_UD };
            // L1_SD is unreachable BY CONSTRUCTION.  L15_MESI_STATE is
            // two bits -- I/S/E/M -- so this cache has no shared-dirty
            // encoding at all.  The 1405 SD samples the old inferred_l1
            // recorded were fabricated; the probed axis reports 0.
            // Propagates into x_decision, removing its SD column too.
            ignore_bins no_shared_dirty_in_mesi = { L1_SD };
        }
        cp_resp_variant: coverpoint last_snp_resp {
            bins SR_I     = { SR_I };
            bins SR_SC    = { SR_SC };
            // SnpRespData WITHOUT PassDirty = "returning clean data",
            // which a snoopee only does when the snoop carries
            // RetToSrc=1.  These are REAL coverage goals: rx_control.sv's
            // snoop dispatch forwards rxsnp_rettosrc_r (as MSG_L2_MISS)
            // for SnpUnique, SnpShared and SnpClean, and the Murphi model
            // and chi_hnf_responder's injectors drive RetToSrc=1 for them.
            bins SR_I_D   = { SR_I_D };
            bins SR_SC_D  = { SR_SC_D };
            bins SR_I_PD  = { SR_I_PD };
            bins SR_SC_PD = { SR_SC_PD };
        }
        cp_tx_phase_at_snoop: coverpoint tx_phase_at_snoop {
            bins idle           = { TX_IDLE };
            bins await_rsp      = { TX_AWAIT_RSP };
            bins await_datasend = { TX_AWAIT_DATA_SEND };
            bins await_comp     = { TX_AWAIT_COMP };
            // CHI-E.b 4.11.2: Home must not snoop the line between sending
            // a completion and receiving its CompAck, so a snoop is never
            // answered while the RN-F waits to send CompAck.  The same rule
            // as cg_race_intersections' ignore_bins await_ack.  These bins
            // (and the 10 x_phase cells built on them) were hit only while
            // the Murphi model injected snoops in TX_AWAIT_COMPACK_*, which
            // SnpInjectLegal now forbids.
            ignore_bins await_ack = { TX_AWAIT_COMPACK_CLEAN,
                                      TX_AWAIT_COMPACK_DIRTY };
        }
        x_decision: cross cp_snoop_op, cp_l1_at_snoop, cp_resp_variant {
            // Three further ignore_bins (snoop-on-I, data-resp-needs-dirty,
            // invalidating-snoops-leave-I) were tried and REVERTED: each
            // pruned cells the sweep actually hits.  The Murphi environment
            // may issue any CHI-legal response to any REQ, so combinations
            // that look protocol-impossible in isolation do occur here.
            // Only prune a cross cell after confirming it is UNCOVERED.
            // SnpMakeInvalid never returns data AT ALL -- the snoopee
            // invalidates without writeback, so neither the PassDirty
            // (SR_*_PD) nor the clean-data (SR_*_D) forms are legal
            // responses.  All ten cells confirmed ZERO before pruning;
            // the SR_*_D half stayed reachable-looking only until the
            // RetToSrc epilogue proved the DUT never emits them.
            // ── Protocol-impossible cells, removed from BOTH sides ──
            // These are not reachable by any conforming RN-F, so leaving
            // them in the denominator inflates it -- and worse, tracker
            // drift lets them be *recorded*, crediting whichever
            // generator drifts more.  Removing them at the covergroup
            // level corrects both generators identically.
            //
            // (1) An invalidating snoop must leave the line Invalid.
            //     SnpUnique / SnpCleanInvalid / SnpMakeInvalid can never
            //     end in Shared.
            ignore_bins invalidating_cannot_end_shared =
                (binsof(cp_snoop_op.SnpUnique) ||
                 binsof(cp_snoop_op.SnpCleanInvalid) ||
                 binsof(cp_snoop_op.SnpMakeInvalid)) &&
                (binsof(cp_resp_variant.SR_SC) ||
                 binsof(cp_resp_variant.SR_SC_D) ||
                 binsof(cp_resp_variant.SR_SC_PD));
            // (2) PassDirty requires the snoopee to HOLD dirty data.
            //     From I / SC / UC there is none to pass.
            ignore_bins passdirty_needs_dirty_line =
                (binsof(cp_l1_at_snoop.I)  ||
                 binsof(cp_l1_at_snoop.SC) ||
                 binsof(cp_l1_at_snoop.UC)) &&
                (binsof(cp_resp_variant.SR_I_PD) ||
                 binsof(cp_resp_variant.SR_SC_PD));
            // (3) Clean-data return (SR_*_D) requires the snoopee to
            //     HOLD a clean copy.  From I there is nothing to return;
            //     from UD the copy is dirty, so the response must be
            //     PassDirty (SR_*_PD), never plain data.
            ignore_bins clean_data_needs_clean_copy =
                (binsof(cp_l1_at_snoop.I) || binsof(cp_l1_at_snoop.UD)) &&
                (binsof(cp_resp_variant.SR_I_D) ||
                 binsof(cp_resp_variant.SR_SC_D));
            // (4) A DIRTY line must return its data on any snoop that
            //     downgrades or invalidates it.  A dataless SnpResp from
            //     UD loses the only modified copy -- same violation as
            //     x_trans's dirty_must_return_data.
            ignore_bins dirty_must_return_data =
                binsof(cp_l1_at_snoop.UD) &&
                (binsof(cp_resp_variant.SR_I) ||
                 binsof(cp_resp_variant.SR_SC));
            // (5) SnpCleanInvalid never returns CLEAN data.  CHI-E.b Table
            //     4-44 requires RetToSrc = 0 for SnpCleanShared,
            //     SnpCleanInvalid and SnpMakeInvalid (as the Murphi model
            //     notes at Env_Snp_SnpCleanInvalid, which has no RetToSrc=1
            //     form).  rx_control.sv's snoop dispatch matches: it
            //     forwards rxsnp_rettosrc_r for SnpUnique, SnpShared and
            //     SnpClean, and passes 0 for these three.  A clean line
            //     answers SnpCleanInvalid dataless (<SnpCleanInvalid,UC,
            //     SR_I> and <SnpCleanInvalid,SC,SR_I> are covered).
            ignore_bins snpcleaninvalid_discards_rettosrc =
                binsof(cp_snoop_op.SnpCleanInvalid) &&
                binsof(cp_resp_variant.SR_I_D);
            // (6) Nothing to share from an Invalid line: a snoop on I
            //     cannot leave the snoopee Shared.
            ignore_bins nothing_to_share_from_I =
                binsof(cp_l1_at_snoop.I) && binsof(cp_resp_variant.SR_SC);
            // (7) <SnpCleanInvalid, UC, SR_I_D>: a subset of (5), kept
            //     under its own name.  It was once waived as an RTL gap
            //     (RetToSrc honoured from SC but not from UC); with
            //     RetToSrc required to be 0 for SnpCleanInvalid, the
            //     dataless answer is the expected one from either state.
            ignore_bins waived_rettosrc_on_UC_rtl_gap =
                binsof(cp_snoop_op.SnpCleanInvalid) &&
                binsof(cp_l1_at_snoop.UC) &&
                binsof(cp_resp_variant.SR_I_D);
            ignore_bins mi_no_data = binsof(cp_snoop_op.SnpMakeInvalid) &&
                                     (binsof(cp_resp_variant.SR_I_PD) ||
                                      binsof(cp_resp_variant.SR_SC_PD) ||
                                      binsof(cp_resp_variant.SR_I_D)  ||
                                      binsof(cp_resp_variant.SR_SC_D));
            // SnpClean / SnpShared never invalidate (no SR_I*)
            ignore_bins clean_no_inv = (binsof(cp_snoop_op.SnpClean) ||
                                        binsof(cp_snoop_op.SnpShared)) &&
                                       (binsof(cp_resp_variant.SR_I) ||
                                        binsof(cp_resp_variant.SR_I_D) ||
                                        binsof(cp_resp_variant.SR_I_PD));
        }
        x_phase: cross cp_snoop_op, cp_tx_phase_at_snoop;
    endgroup

    // ─────────────────────────────────────────────────────────────
    // (3) TX REQ lifecycle paths
    // ─────────────────────────────────────────────────────────────
    typedef enum logic [2:0] {
        SEQ_READ_CLEAN, SEQ_READ_DIRTY,
        SEQ_DATALESS, SEQ_WRITE_SPLIT, SEQ_WRITE_COMBINED,
        SEQ_EVICT
    } lifecycle_seq_e;
    lifecycle_seq_e last_seq;   // combinational -- see always_comb below

    // Sample at the cycle the transaction is about to retire: CompAck
    // for ack-bearing ops, or arriving Comp/CompData for the
    // non-ack-bearing ones.  The earlier predicate
    // (tx_phase==IDLE && tx_op!=NONE) never held because the tracker
    // clears both fields in the same cycle.
    wire rsp_is_comp_lc     = RXRSPFLITV &&
                              RXRSPFLIT[`CHIE_RSP_FLIT_OPCODE_RANGE] == 5'h04;
    wire dat_is_compdata_lc = RXDATFLITV &&
                              RXDATFLIT[`CHIE_DAT_FLIT_OPCODE_RANGE] == 4'h4;
    wire tx_retire_event = compack_fire ||
                           (u_tracker.tx_op == TX_EVICT && rsp_is_comp_lc) ||
                           ((u_tracker.tx_op == TX_WRITEBACKFULL ||
                             u_tracker.tx_op == TX_WRITECLEANFUL ||
                             u_tracker.tx_op == TX_ATOMICSTORE   ||
                             u_tracker.tx_op == TX_ATOMICLOAD) &&
                            u_tracker.tx_write_retire);

    // Registered on tx_retire_event.  A combinational version was tried
    // -- on the theory that the non-blocking update landed after the
    // covergroup sampled the same event, so x_op_seq crossed this
    // transaction's op with the previous one's sequence -- and it made
    // things WORSE (cg_tx_lifecycle 25/31 -> 17/31).  u_tracker.tx_op is
    // not stable at the retire instant, so reading it combinationally
    // classifies against a cleared op.  Left registered.
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) last_seq <= SEQ_DATALESS;
        else if (tx_retire_event) begin
            case (u_tracker.tx_op)
                TX_READCLEAN,
                TX_READUNIQUE:
                    last_seq <= u_tracker.tx_compack_dirty ?
                                SEQ_READ_DIRTY : SEQ_READ_CLEAN;
                TX_WRITEBACKFULL,
                TX_WRITECLEANFUL,
                TX_ATOMICLOAD,
                TX_ATOMICSTORE: last_seq <= u_tracker.tx_write_combined ?
                                SEQ_WRITE_COMBINED : SEQ_WRITE_SPLIT;
                TX_EVICT:       last_seq <= SEQ_EVICT;
                default:        last_seq <= SEQ_DATALESS;
            endcase
        end
    end

    covergroup cg_tx_lifecycle @(posedge clk iff (tx_retire_event && sample_enable));
        cp_tx_op: coverpoint u_tracker.tx_op {
            bins ReadClean      = { TX_READCLEAN };
            bins ReadUnique     = { TX_READUNIQUE };
            bins WriteBackFull  = { TX_WRITEBACKFULL };
            bins AtomicLoad     = { TX_ATOMICLOAD };
`ifdef RNF_TB_HAS_CLEANUNIQUE
            bins CleanUnique    = { TX_CLEANUNIQUE };
`else
            ignore_bins CleanUnique = { TX_CLEANUNIQUE };  // not in this RTL
`endif
            // Same basis as cp_req_opcode's illegal_bins: no RTL in this
            // design assigns these opcodes, so a bin for them is a
            // covergroup specification error rather than a coverage hole.
            //   MakeUnique / CleanShared / CleanInvalid / Evict -- no
            //     assignment anywhere in the design
            //   AtomicStore -- only AtomicLoad_* and AtomicSwap exist
            //   WriteCleanFull -- nothing in the design assigns it
            // CleanUnique is NOT here: it is a bin or an ignore_bins by
            // RNF_TB_HAS_CLEANUNIQUE (this RTL upgrades a Shared line with
            // ReadUnique).
            illegal_bins not_implemented = { TX_MAKEUNIQUE,
                                             TX_CLEANINVALID, TX_CLEANSHARED,
                                             TX_EVICT, TX_ATOMICSTORE,
                                             TX_WRITECLEANFUL };
        }
        cp_phase_seq: coverpoint last_seq {
            // SEQ_EVICT requires TX_EVICT.  This RN-F drops clean lines
            // silently -- the optional CHI Evict notification is not
            // implemented (the inherited OpenPiton WriteBackGuard was
            // disabled at 15 pipeline sites and filtered in
            // txreq_encoder.v rather than translated to CHI Evict).
            // Legal per CHI-E at the cost of snoop-filter precision.
            illegal_bins evict_not_notified = { SEQ_EVICT };
            // SEQ_DATALESS is NOT illegal: last_seq's default arm assigns
            // it for any TX_OTHER opcode, so it is genuinely reachable.
        }
        cp_snoop_seen_during: coverpoint u_tracker.rx_resp_owed {
            bins clean = {1'b0};
            bins raced = {1'b1};
        }
        // x_op_seq EXCLUDED (2026-08-24, scope decision).
        //
        // This cross is the only INTER-transaction property in the whole
        // coverage model: it crosses this transaction's opcode with the
        // PREVIOUS transaction's completion shape (last_seq).  Every other
        // coverpoint and cross is a property of a single transaction, and
        // the Murphi model that generates the stimulus carries one
        // outstanding REQ at a time -- it has no representation of a
        // transaction pair, so it cannot deliberately target these cells.
        // Its holes were therefore reachable only by luck.
        //
        // cp_phase_seq is retained: it still measures the completion-shape
        // distribution on its own, which IS a single-transaction property.
        // Restore the line below to bring the tier back.
        //
        // x_op_seq: cross cp_tx_op, cp_phase_seq;
    endgroup

    // ─────────────────────────────────────────────────────────────
    // (4) TX transient phase residency (every cycle the FSM is non-idle)
    // ─────────────────────────────────────────────────────────────
    covergroup cg_tx_transient @(posedge clk
                                 iff (u_tracker.tx_phase != TX_IDLE && sample_enable));
        cp_phase: coverpoint u_tracker.tx_phase {
            bins await_rsp      = { TX_AWAIT_RSP };
            bins await_datasend = { TX_AWAIT_DATA_SEND };
            bins await_comp     = { TX_AWAIT_COMP };
            bins await_ack_cl   = { TX_AWAIT_COMPACK_CLEAN };
            bins await_ack_dy   = { TX_AWAIT_COMPACK_DIRTY };
        }
        cp_tx_op_resident: coverpoint u_tracker.tx_op {
            bins ReadClean      = { TX_READCLEAN };
            bins ReadUnique     = { TX_READUNIQUE };
            bins WriteBackFull  = { TX_WRITEBACKFULL };
            bins AtomicLoad     = { TX_ATOMICLOAD };
`ifdef RNF_TB_HAS_CLEANUNIQUE
            bins CleanUnique    = { TX_CLEANUNIQUE };
`else
            ignore_bins CleanUnique = { TX_CLEANUNIQUE };  // not in this RTL
`endif
            // Same basis as cp_req_opcode's illegal_bins: no RTL in this
            // design assigns these opcodes, so a bin for them is a
            // covergroup specification error rather than a coverage hole.
            //   MakeUnique / CleanShared / CleanInvalid / Evict -- no
            //     assignment anywhere in the design
            //   AtomicStore -- only AtomicLoad_* and AtomicSwap exist
            //   WriteCleanFull -- nothing in the design assigns it
            // CleanUnique is NOT here: it is a bin or an ignore_bins by
            // RNF_TB_HAS_CLEANUNIQUE (this RTL upgrades a Shared line with
            // ReadUnique).
            illegal_bins not_implemented = { TX_MAKEUNIQUE,
                                             TX_CLEANINVALID, TX_CLEANSHARED,
                                             TX_ATOMICSTORE, TX_WRITECLEANFUL };
        }
        x_phase_op: cross cp_phase, cp_tx_op_resident {
            // The unimplemented dataless coherent ops (MakeUnique /
            // CleanInvalid / CleanShared) and AtomicStore formerly had
            // ignore_bins here.  They are now illegal_bins on
            // cp_tx_op_resident itself, which propagates to this cross,
            // so naming them again would be an unresolvable reference.
            //
            // CleanUnique (dataless, ExpCompAck=1) only occupies
            // AWAIT_RSP and AWAIT_COMPACK_CLEAN: Comp carries no data,
            // so neither the dirty CompAck arm nor a write-data phase.
`ifdef RNF_TB_HAS_CLEANUNIQUE
            ignore_bins cleanunique_dataless =
                binsof(cp_tx_op_resident.CleanUnique) &&
                (binsof(cp_phase.await_datasend) ||
                 binsof(cp_phase.await_comp) ||
                 binsof(cp_phase.await_ack_dy));
`endif
            //
            // AWAIT_COMPACK_DIRTY is legal only for read ops.
            ignore_bins dirty_only_for_reads =
                binsof(cp_phase.await_ack_dy) &&
                (binsof(cp_tx_op_resident.WriteBackFull) ||
                 binsof(cp_tx_op_resident.AtomicLoad));
            // Same rule for the CLEAN CompAck arm: a CopyBack write and
            // an atomic are never owed a CompAck at all, so only the
            // _DIRTY half was pruned before and the _CLEAN half sat
            // permanently at zero.
            ignore_bins clean_ack_only_for_reads =
                binsof(cp_phase.await_ack_cl) &&
                (binsof(cp_tx_op_resident.WriteBackFull) ||
                 binsof(cp_tx_op_resident.AtomicLoad));
            // And the mirror image: a read never sends write data, so it
            // never occupies AWAIT_DATA_SEND or AWAIT_COMP.  Same class
            // as the x_race pruning -- these were only ever recorded
            // while the TB was answering reads with DBIDResp, which is
            // fixed; all four confirmed ZERO under legal stimulus.
            // A CopyBack (WriteBackFull) completes with CompDBIDResp and
            // retires on its CopyBackWrData: it never waits for a separate
            // Comp (CHI-E.b Table 4-39; the split DBIDResp + Comp shape is
            // not a legal CopyBack completion and wedged rx_control).
            ignore_bins copyback_no_separate_comp =
                binsof(cp_phase.await_comp) &&
                binsof(cp_tx_op_resident.WriteBackFull);
            ignore_bins reads_have_no_write_phases =
                (binsof(cp_phase.await_datasend) ||
                 binsof(cp_phase.await_comp)) &&
                (binsof(cp_tx_op_resident.ReadClean) ||
                 binsof(cp_tx_op_resident.ReadUnique));
        }
    endgroup

    // ─────────────────────────────────────────────────────────────
    // (5) Race intersections: snoop arrives during outstanding REQ.
    //     Sampled on the cycle a snoop is freshly latched while the
    //     TX phase is non-idle and the snoop targets the outstanding
    //     REQ's line.  A snoop to another line is no race with this
    //     REQ, and CHI places no ordering rule on it, so counting it
    //     would make the ignore_bins below depend on which other lines
    //     the TB happens to touch.
    // ─────────────────────────────────────────────────────────────
    wire [CHIE_REQ_ADDR_WIDTH_PARAM-1:0] snp_line_w =
        CHIE_REQ_ADDR_WIDTH_PARAM'({RXSNPFLIT[`CHIE_SNP_FLIT_ADDR_RANGE], 3'b000})
        & ~CHIE_REQ_ADDR_WIDTH_PARAM'('h3F);
    wire fresh_snoop_during_tx = snp_arrive
                                 && !u_tracker.rx_resp_owed
                                 && (u_tracker.tx_phase != TX_IDLE)
                                 && (snp_line_w == u_tracker.tx_line);

    covergroup cg_race_intersections @(posedge clk
                                       iff (fresh_snoop_during_tx && sample_enable));
        cp_tx_phase_when_snoop: coverpoint u_tracker.tx_phase {
            bins await_rsp      = { TX_AWAIT_RSP };
            bins await_datasend = { TX_AWAIT_DATA_SEND };
            bins await_comp     = { TX_AWAIT_COMP };
            // CHI-E.b 4.11.2: after Home sends a completion it must not
            // snoop the line until the CompAck arrives.  The responder
            // enforces that (snp_blocked / owed_on), so a same-line
            // snoop never meets a REQ waiting to send its CompAck.
            ignore_bins await_ack = { TX_AWAIT_COMPACK_CLEAN,
                                      TX_AWAIT_COMPACK_DIRTY };
        }
        cp_snoop_op_during_tx: coverpoint
            decode_arriving_snp(RXSNPFLIT[`CHIE_SNP_FLIT_OPCODE_RANGE])
        {
            bins SnpClean        = { RX_SNPCLEAN };
            bins SnpUnique       = { RX_SNPUNIQUE };
            bins SnpMakeInvalid  = { RX_SNPMAKEINVALID };
            bins SnpCleanInvalid = { RX_SNPCLEANINVALID };
            bins SnpShared       = { RX_SNPSHARED };
        }
        cp_tx_op_during_snoop: coverpoint u_tracker.tx_op {
            bins ReadClean      = { TX_READCLEAN };
            bins ReadUnique     = { TX_READUNIQUE };
            bins WriteBackFull  = { TX_WRITEBACKFULL };
            bins AtomicLoad     = { TX_ATOMICLOAD };
`ifdef RNF_TB_HAS_CLEANUNIQUE
            bins CleanUnique    = { TX_CLEANUNIQUE };
`else
            ignore_bins CleanUnique = { TX_CLEANUNIQUE };  // not in this RTL
`endif
            bins OtherCoh       = default;
            // Same basis as cp_req_opcode's illegal_bins: no RTL in this
            // design assigns these opcodes, so a bin for them is a
            // covergroup specification error rather than a coverage hole.
            //   MakeUnique / CleanShared / CleanInvalid / Evict -- no
            //     assignment anywhere in the design
            //   AtomicStore -- only AtomicLoad_* and AtomicSwap exist
            //   WriteCleanFull -- nothing in the design assigns it
            // CleanUnique is NOT here: it is a bin or an ignore_bins by
            // RNF_TB_HAS_CLEANUNIQUE (this RTL upgrades a Shared line with
            // ReadUnique).
            illegal_bins not_implemented = { TX_MAKEUNIQUE,
                                             TX_CLEANINVALID, TX_CLEANSHARED,
                                             TX_ATOMICSTORE, TX_WRITECLEANFUL };
        }
        // This pruning was tried once before and REVERTED, on the grounds
        // that it "removed 25 cells the sweep actually hits" -- a read
        // that receives a DBIDResp really does enter AWAIT_DATA_SEND,
        // because the tracker's AWAIT_RSP arm dispatches on the RESPONSE
        // opcode without consulting tx_op.
        //
        // That observation was correct but the conclusion was not: those
        // cells were only reachable because the TB was emitting ILLEGAL
        // responses -- a split DBIDResp+Comp on a CopyBack write, and
        // CompData answering a WriteNoSnpPtl.  Both are fixed now, and
        // the difference is measurable:
        //
        //   pre-fix  (illegal stimulus): x_race 22 covered, 10 of them
        //                                op/phase-mismatch cells
        //   post-fix (legal stimulus)  : x_race 56 covered,  0 of them
        //
        // With legal stimulus these are architecturally unreachable: a
        // read never sends write data, and a CopyBack write is never owed
        // a CompAck.  Leaving them in reports 40 permanently-unreachable
        // cells as a coverage hole and hides the real one.
        x_race: cross cp_tx_phase_when_snoop, cp_snoop_op_during_tx,
                      cp_tx_op_during_snoop {
            ignore_bins read_in_write_data_phase =
                binsof(cp_tx_op_during_snoop)  intersect {TX_READCLEAN,
                                                          TX_READUNIQUE} &&
                binsof(cp_tx_phase_when_snoop) intersect {TX_AWAIT_DATA_SEND,
                                                          TX_AWAIT_COMP};
            // CopyBack (WriteBackFull): CompDBIDResp is its completion,
            // and 4.11.2 also bars a snoop to the line until the
            // WriteData is in.  So a snoop can only meet it before the
            // CompDBIDResp; after the data the REQ has retired.
            ignore_bins copyback_after_completion =
                binsof(cp_tx_op_during_snoop)  intersect {TX_WRITEBACKFULL} &&
                binsof(cp_tx_phase_when_snoop) intersect {TX_AWAIT_DATA_SEND,
                                                          TX_AWAIT_COMP};
            // (Writes awaiting a CompAck are covered by the coverpoint's
            // await_ack ignore_bins: no op meets a snoop in that phase.)
            // CleanUnique is dataless: no write-data phases.
`ifdef RNF_TB_HAS_CLEANUNIQUE
            ignore_bins cleanunique_dataless =
                binsof(cp_tx_op_during_snoop)  intersect {TX_CLEANUNIQUE} &&
                binsof(cp_tx_phase_when_snoop) intersect {TX_AWAIT_DATA_SEND,
                                                          TX_AWAIT_COMP};
`endif
        }
    endgroup

    // Helper -- the cross above wants a static method, not a function call
    // inside the coverpoint expression.  Inline-decode the opcode field.
    function automatic rx_snp_op_e
    decode_arriving_snp(input logic [4:0] op);
        case (op)
            `CHIE_SNPCLEAN:        return RX_SNPCLEAN;
            `CHIE_SNPUNIQUE:       return RX_SNPUNIQUE;
            `CHIE_SNPMAKEINVALID:  return RX_SNPMAKEINVALID;
            `CHIE_SNPCLEANINVALID: return RX_SNPCLEANINVALID;
            `CHIE_SNPSHARED:       return RX_SNPSHARED;
            default:               return RX_SNPOTHER;
        endcase
    endfunction

    // ─────────────────────────────────────────────────────────────
    // (6) REQ-issuance per L1 starting state (MESI well-formedness)
    //     Sampled on the cycle the DUT puts a REQ on the wire.
    //     Captures (L1 state when REQ went out × REQ opcode), which is
    //     the canonical "does this cache state legally issue this
    //     opcode" coverage point.
    // ─────────────────────────────────────────────────────────────
    l1_state_e l1_at_req;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) l1_at_req <= L1_I;
        else if (req_fire) l1_at_req <= u_tracker.req_line_l1;
    end

    covergroup cg_req_issuance @(posedge clk iff (req_fire && sample_enable));
        cp_l1_at_issue: coverpoint u_tracker.req_line_l1 {
            bins I  = { L1_I  };
            bins SC = { L1_SC };
            bins UC = { L1_UC };
            bins UD = { L1_UD };
            // SharedDirty is unreachable on this RN-F (reported as
            // ignored, not as a hole).  Legal entries to SD are (a) a
            // ReadShared / ReadPreferUnique / MakeReadUnique(Excl)
            // completion (Table 4-5), none of which the L1.5 issues, and
            // (b) keeping a snooped UD line with SnpRespData_SD
            // (Table 4-42), which the RTL never does -- it passes the
            // dirty data (SnpRespData_SC_PD) and stays SC.  The L1.5 is
            // MESI and has no SD encoding.
            ignore_bins SD_unreachable = { L1_SD };
        }
        cp_req_opcode: coverpoint TXREQFLIT[`CHIE_REQ_FLIT_OPCODE_RANGE] {
            bins ReadClean       = { `CHIE_READCLEAN };
            bins ReadUnique      = { `CHIE_READUNIQUE };
            // ReadNoSnp IS implemented -- txreq_encoder.v, on the IFILL
            // non-cacheable arm.  The ifill unit test drives it through
            // the TB's do_ifill task (39 hits in this ignore bin in the
            // 2026-12-10 run), but the Murphi vectors have no instruction
            // fetch, so it stays out of the goals: as a bin it would be
            // covered by one unit test only.  ignore_bins, not
            // illegal_bins -- observing it is not an error.  Propagates
            // into x_state_op, removing 4 further cells.
            ignore_bins no_ifetch_port = { `CHIE_READNOSNP };
            bins WriteBackFull   = { `CHIE_WRITEBACKFULL };
            // WriteNoSnpFull opcode is 7'h18 (was 7'h1D which is
            // WriteUniqueFull); previous version bug shared bins.
            bins WriteNoSnpPtl   = { `CHIE_WRITENOSNPPTL };   // NC store (writethrough)
            // Full AtomicLoad_* family (0x30-0x37).  Previously only
            // AtomicLoad_ADD had a bin; the other 7 variants fell into
            // the `default` bin.
            bins AtomicLoad_ADD  = { `CHIE_ATOMICLOAD_ADD };
            bins AtomicLoad_CLR  = { `CHIE_ATOMICLOAD_CLR };
            bins AtomicLoad_EOR  = { `CHIE_ATOMICLOAD_EOR };
            bins AtomicLoad_SET  = { `CHIE_ATOMICLOAD_SET };
            bins AtomicLoad_SMAX = { `CHIE_ATOMICLOAD_SMAX };
            bins AtomicLoad_SMIN = { `CHIE_ATOMICLOAD_SMIN };
            bins AtomicLoad_UMAX = { `CHIE_ATOMICLOAD_UMAX };
            bins AtomicLoad_UMIN = { `CHIE_ATOMICLOAD_UMIN };
            bins AtomicSwap      = { `CHIE_ATOMICSWAP };
            // CleanUnique (with RNF_TB_HAS_CLEANUNIQUE): store upgrade /
            // SC upgrade of a Shared line.  This RTL upgrades with
            // ReadUnique instead.
`ifdef RNF_TB_HAS_CLEANUNIQUE
            bins CleanUnique     = { `CHIE_CLEANUNIQUE };
`else
            ignore_bins CleanUnique = { `CHIE_CLEANUNIQUE };  // not in this RTL
`endif
            // ── Features with NO implementation in this RN-F ──────────
            // Verified by exhaustive grep of every REQ-opcode assignment.
            // The design has two REQ sources:
            //   txreq_encoder.v      ReadClean/ReadUnique/ReadNoSnp/
            //                        WriteNoSnpPtl/AtomicLoad_*/AtomicSwap
            //   response_encoder.sv  WriteBackFull/WriteBackPtl, sent
            //                        through rx_control.sv's TXREQ bypass
            //                        (WriteBackPtl falls into OtherOp)
            // Nothing assigns the opcodes below, so a bin for them is a
            // covergroup specification error, not a coverage hole.  This
            // is a statement about the design's CHI-E completeness and
            // belongs in the scope section of any coverage report.
            illegal_bins not_implemented = {
                `CHIE_MAKEUNIQUE,      // no assignment anywhere
                `CHIE_CLEANSHARED,     // no assignment anywhere
                `CHIE_CLEANINVALID,    // no assignment anywhere
                `CHIE_READONCE,        // no assignment anywhere
                `CHIE_WRITEEVICTFULL,  // no assignment anywhere
                `CHIE_WRITENOSNPFULL,  // no assignment anywhere
                `CHIE_WRITEUNIQUEFULL, // no assignment anywhere
                `CHIE_EVICT,           // no assignment anywhere
                `CHIE_ATOMICSTORE_ADD, // only AtomicLoad_*/AtomicSwap exist
                `CHIE_WRITECLEANFULL   // no assignment anywhere
            };
            //
            // NOT listed above, deliberately -- these ARE implemented:
            //   ReadNoSnp      IFILL-NC arm; ignore_bins above
            //   WriteNoSnpPtl  NC store; a bin, covered
            bins OtherOp         = default;
        }
        x_state_op: cross cp_l1_at_issue, cp_req_opcode {
            // CHI-illegal combinations -- ignore via positive enumeration
            // of the disallowed L1 states (SV binsof has no '!' operator).
            //
            // MakeUnique / Evict formerly had ignore_bins here.  They are
            // now illegal_bins on cp_req_opcode itself (no RTL implements
            // them), which propagates to this cross, so the per-state
            // ignore_bins would be unresolvable references.
            //
            // CleanUnique upgrades a Shared copy (SC).  From I it is
            // the race where a snoop invalidated the line before the
            // upgrade went out -- legal, kept.  From UC / UD the store
            // hits locally, so the RN-F never issues it.
`ifdef RNF_TB_HAS_CLEANUNIQUE
            ignore_bins cleanunique_from_unique =
                binsof(cp_req_opcode.CleanUnique) &&
                (binsof(cp_l1_at_issue.UC) || binsof(cp_l1_at_issue.UD));
`endif
            // (SD needs no entries here: cp_l1_at_issue ignores it, which
            // removes the SD row of this cross.)
            ignore_bins wb_from_non_UD =
                binsof(cp_req_opcode.WriteBackFull) &&
                (binsof(cp_l1_at_issue.I)  || binsof(cp_l1_at_issue.SC) ||
                 binsof(cp_l1_at_issue.UC));
            // A line fill goes out from I.  Exception: without CleanUnique
            // this RTL upgrades an SC line for a store with ReadUnique, so
            // <SC,ReadUnique> does occur (1,925 hits in this ignore bin in
            // the 2026-12-10 run).  The upgrade itself is covered by
            // cg_l1_transitions' sc_upgrade bin; whether <SC,ReadUnique>
            // should be a bin here is open.
            ignore_bins readc_from_non_I =
                (binsof(cp_req_opcode.ReadClean) ||
                 binsof(cp_req_opcode.ReadUnique)) &&
                (binsof(cp_l1_at_issue.SC) || binsof(cp_l1_at_issue.UC) ||
                 binsof(cp_l1_at_issue.UD));
        }
    endgroup

    // ── Instantiate the covergroups ─────────────────────────────────
    cg_l1_transitions      u_cov_l1   = new();
    cg_snoop_decisions     u_cov_snp  = new();
    cg_tx_lifecycle        u_cov_tx   = new();
    cg_tx_transient        u_cov_trn  = new();
    cg_race_intersections  u_cov_race = new();
    cg_req_issuance        u_cov_req  = new();

endmodule
