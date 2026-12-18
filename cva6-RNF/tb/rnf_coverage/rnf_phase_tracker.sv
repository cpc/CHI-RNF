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
 * rnf_phase_tracker.sv
 *
 * Reconstructs the Murphi-level RN-F state (tx_phase, tx_op,
 * rx_snp_op, l1_state-as-inferred) by observing CHI flits at the TB
 * boundary.  No invasive bind into the L1.5 internals.
 *
 * Drives clean output signals the covergroups can sample:
 *   tx_phase      : enum mirroring rnf_fsm.m's TxPhase
 *   tx_op         : the in-flight CHI REQ opcode (or tx_None)
 *   rx_snp_op     : the in-flight RX snoop opcode (or rx_None)
 *   rx_resp_owed  : bool, is a SnpResp pending from RN-F
 *   tx_compack_dirty : bool, true when the just-received CompData
 *                      carried dirty (PD) data
 *
 * The L1 cache state itself can only be inferred from the wire
 * traffic (CompData_UC vs _UD_PD, etc.).  We expose `inferred_l1`
 * which tracks what the RN-F *should* hold based on CHI responses
 * seen.  Useful as a sanity-check delta against any future bind into
 * the real L1.5 MESI register.
 *
 * Intended use: instantiated inside rnf_ip_tb and tapped into the CHI
 * wires that connect the DUT to chi_hnf_responder.
 */

`include "rnf_param.v"
`include "rnf_defines.v"
`include "chie_defines.v"

module rnf_phase_tracker
    import rnf_cov_pkg::*;
    `RNF_PARAM (
    input  logic clk,
    input  logic rst_n,

    // Snoop side from responder -> DUT
    input  logic                          RXSNPFLITV,
    input  logic [`CHIE_SNP_FLIT_RANGE]   RXSNPFLIT,

    // Response side from responder -> DUT
    input  logic                          RXRSPFLITV,
    input  logic [`CHIE_RSP_FLIT_RANGE]   RXRSPFLIT,
    input  logic                          RXDATFLITV,
    input  logic [`CHIE_DAT_FLIT_RANGE]   RXDATFLIT,

    // Request side from DUT -> responder
    input  logic                          TXREQFLITV,
    input  logic [`CHIE_REQ_FLIT_RANGE]   TXREQFLIT,
    input  logic                          TXRSPFLITV,
    input  logic [`CHIE_RSP_FLIT_RANGE]   TXRSPFLIT,
    input  logic                          TXDATFLITV,
    input  logic [`CHIE_DAT_FLIT_RANGE]   TXDATFLIT
);

    // Sampled / inferred signals -- public for covergroup binding.
    // Enums come from rnf_cov_pkg.
    tx_phase_e   tx_phase;
    tx_op_e      tx_op;
    // 64-byte line of the tracked REQ, latched when it leaves IDLE.
    // Lets cg_race_intersections count only snoops to that line.
    logic [CHIE_REQ_ADDR_WIDTH_PARAM-1:0] tx_line;
    rx_snp_op_e  rx_snp_op;
    logic        rx_resp_owed;
    logic        tx_compack_dirty;
    // L1 state inferred from CHI traffic, kept PER LINE (line_l1 below).
    //   req_line_l1 : state of the line of the REQ now on TXREQFLIT, as
    //                 it was before this cycle's updates -- what
    //                 cg_req_issuance samples.
    //   snp_line_l1 : state of the line of the pending snoop.
    //   inferred_l1 : state of the line most recently updated (kept for
    //                 compatibility / debug).
    // A single global state used to carry one line's state over to the
    // next line, so multi-line traffic (the unit tests) sampled the wrong
    // state -- e.g. <I,CleanUnique> for a store upgrade of an SC line.
    l1_state_e   inferred_l1;
    l1_state_e   req_line_l1;
    l1_state_e   snp_line_l1;
    logic [CHIE_REQ_ADDR_WIDTH_PARAM-1:0] rx_snp_line;   // line of the pending snoop

    // ── Decode helpers ─────────────────────────────────────────────
    // Opcode constants come from chie_defines.v -- NEVER hand-written.
    // Previously 7'h0B/7'h0A/7'h00 were used for MakeUnique/CleanUnique/
    // Evict; those are CleanUnique/MakeUnique/ReqLCrdReturn respectively,
    // so the first two were swapped and Evict matched link-credit returns.
    // TX_ATOMICLOAD also matched only AtomicLoad_ADD, sending the other
    // seven variants and AtomicSwap to TX_OTHER -- which is why
    // cg_tx_lifecycle lagged every other covergroup.
    function automatic tx_op_e decode_req_opcode(input logic [6:0] op);
        case (op)
            `CHIE_READCLEAN:       return TX_READCLEAN;
            `CHIE_READUNIQUE:      return TX_READUNIQUE;
            `CHIE_MAKEUNIQUE:      return TX_MAKEUNIQUE;
            `CHIE_CLEANUNIQUE:     return TX_CLEANUNIQUE;
            `CHIE_CLEANINVALID:    return TX_CLEANINVALID;
            `CHIE_CLEANSHARED:     return TX_CLEANSHARED;
            `CHIE_EVICT:           return TX_EVICT;
            `CHIE_WRITEBACKFULL:   return TX_WRITEBACKFULL;
            `CHIE_WRITECLEANFULL:  return TX_WRITECLEANFUL;
            // All AtomicLoad_* variants plus AtomicSwap share the
            // load-shape lifecycle (CompData return), so they collapse
            // onto one tracker state.
            `CHIE_ATOMICLOAD_ADD,  `CHIE_ATOMICLOAD_CLR,
            `CHIE_ATOMICLOAD_EOR,  `CHIE_ATOMICLOAD_SET,
            `CHIE_ATOMICLOAD_SMAX, `CHIE_ATOMICLOAD_SMIN,
            `CHIE_ATOMICLOAD_UMAX, `CHIE_ATOMICLOAD_UMIN,
            `CHIE_ATOMICSWAP:      return TX_ATOMICLOAD;
            `CHIE_ATOMICSTORE_ADD: return TX_ATOMICSTORE;
            default:               return TX_OTHER;
        endcase
    endfunction

    function automatic rx_snp_op_e decode_snp_opcode(input logic [4:0] op);
        case (op)
            `CHIE_SNPCLEAN:        return RX_SNPCLEAN;
            `CHIE_SNPUNIQUE:       return RX_SNPUNIQUE;
            `CHIE_SNPMAKEINVALID:  return RX_SNPMAKEINVALID;
            `CHIE_SNPCLEANINVALID: return RX_SNPCLEANINVALID;
            `CHIE_SNPSHARED:       return RX_SNPSHARED;
            default:               return RX_SNPOTHER;
        endcase
    endfunction

    // ── TX phase reconstruction ────────────────────────────────────
    // Tracks the lifecycle of one outstanding REQ (MSHR depth = 1
    // assumption, matches the Murphi model's scope).  Multi-outstanding
    // extension requires per-TXNID tracking.
    logic        rsp_is_dbidresp;
    logic        rsp_is_compdbid;
    // Set when a write/atomic completes via the COMBINED
    // CompDBIDResp path rather than split DBIDResp->data->Comp.
    // Exposed so cg_tx_lifecycle can distinguish the two shapes.
    logic        tx_write_combined;
    logic        rsp_is_comp;
    logic        dat_is_compdata;
    logic        dat_carries_dirty;

    // CHI RSP opcode (5-bit) field
    wire [4:0] rsp_opcode_w = RXRSPFLIT[`CHIE_RSP_FLIT_OPCODE_RANGE];
    // CHI DAT opcode (4-bit) field
    wire [3:0] dat_opcode_w = RXDATFLIT[`CHIE_DAT_FLIT_OPCODE_RANGE];

    // Opcode constants come from chie_defines.v -- NEVER hand-written.
    // 5'h03 is RetryAck, not DBIDResp; using it here previously meant write
    // transactions never left TX_AWAIT_RSP, so cp_phase could not reach
    // await_datasend / await_comp and cp_phase_seq could not reach
    // SEQ_WRITE_COMBINED.
    assign rsp_is_dbidresp = RXRSPFLITV && (rsp_opcode_w == `CHIE_DBIDRESP);
    assign rsp_is_compdbid = RXRSPFLITV && (rsp_opcode_w == `CHIE_COMPDBIDRESP);
    assign rsp_is_comp     = RXRSPFLITV && (rsp_opcode_w == `CHIE_COMP);
    assign dat_is_compdata = RXDATFLITV && (dat_opcode_w == `CHIE_COMPDATA);
    // Separate response (CHI-E.b 2.3.1.1): Home sends RespSepData and the
    // data comes as DataSepResp beats, in either order.  Both carry the
    // final-state Resp field, and the RN-F may send CompAck once it has
    // RespSepData.  These used to be ignored: the read stayed in
    // TX_AWAIT_RSP and the line's inferred state stayed I.
    wire rsp_is_respsep = RXRSPFLITV && (rsp_opcode_w == `CHIE_RESPSEPDATA);
    wire dat_is_datasep = RXDATFLITV && (dat_opcode_w == `CHIE_DATASEPRESP);
    wire [2:0] rsp_resp = RXRSPFLIT[`CHIE_RSP_FLIT_RESP_RANGE];

    // Write data from the DUT.  Only these opcodes end AWAIT_DATA_SEND:
    // a SnpRespData* flit for a snoop to another line can be on TXDAT
    // in the same window and is not this REQ's data.
    wire [3:0] txdat_opcode_w = TXDATFLIT[`CHIE_DAT_FLIT_OPCODE_RANGE];
    wire txdat_is_wrdata = TXDATFLITV &&
                           (txdat_opcode_w == `CHIE_COPYBACKWRDATA    ||
                            txdat_opcode_w == `CHIE_NONCOPYBACKWRDATA ||
                            txdat_opcode_w == `CHIE_NCBWRDATACOMPACK  ||
                            txdat_opcode_w == `CHIE_WRITEDATACANCEL);

    // Post-state of the L1 when a write/atomic retires (no CompData
    // Resp to consult).
    function automatic l1_state_e retire_l1(input tx_op_e op,
                                            input l1_state_e cur);
        case (op)
            TX_WRITEBACKFULL,
            TX_EVICT:         return L1_I;
            // WriteCleanFull keeps the line resident and pushes the
            // dirty data back: UD -> UC, SD -> SC.
            TX_WRITECLEANFUL: return (cur == L1_UD) ? L1_UC :
                                     (cur == L1_SD) ? L1_SC : cur;
            default:          return cur;   // atomics etc.: unchanged
        endcase
    endfunction

    // A split write (DBIDResp, data, Comp) may get its Comp before the
    // DUT has sent the data; remember it so the data retires the REQ.
    logic tx_comp_early;

    // One-cycle pulse: a write/atomic retires this cycle -- on its first
    // write-data beat when the completion is already in, else on the
    // Comp/CompData in AWAIT_COMP.  tx_op is still valid in this cycle.
    logic tx_write_retire;
    assign tx_write_retire =
        ((tx_phase == TX_AWAIT_DATA_SEND) && txdat_is_wrdata &&
         (tx_write_combined || tx_comp_early || rsp_is_comp || dat_is_compdata)) ||
        ((tx_phase == TX_AWAIT_COMP) && (rsp_is_comp || dat_is_compdata));


    // Snoop-retired event (forward-declared so the TX-FSM always_ff
    // below can use it for the L1 transition update).
    // Any snoop response: SnpResp / SnpRespData, their Ptl form, and the
    // Fwded forms the forwarding snoops (SnpUniqueFwd, ...) answer with.
    wire snp_rsp_v = TXRSPFLITV &&
                     (TXRSPFLIT[`CHIE_RSP_FLIT_OPCODE_RANGE] == `CHIE_SNPRESP ||
                      TXRSPFLIT[`CHIE_RSP_FLIT_OPCODE_RANGE] == `CHIE_SNPRESPFWDED);
    wire snp_dat_v = TXDATFLITV &&
                     (TXDATFLIT[`CHIE_DAT_FLIT_OPCODE_RANGE] == `CHIE_SNPRESPDATA    ||
                      TXDATFLIT[`CHIE_DAT_FLIT_OPCODE_RANGE] == `CHIE_SNPRESPDATAPTL ||
                      TXDATFLIT[`CHIE_DAT_FLIT_OPCODE_RANGE] == `CHIE_SNPRESPDATAFWDED);
    wire snoop_retired = rx_resp_owed && (snp_rsp_v || snp_dat_v);
    // Final state the RN-F reports in its snoop response (Resp field,
    // {PD, state[1:0]}: 00 I, 01 SC, 10 UC/UD, 11 SD).
    wire [2:0] snp_resp_resp = snp_rsp_v ? TXRSPFLIT[`CHIE_RSP_FLIT_RESP_RANGE]
                                         : TXDATFLIT[`CHIE_DAT_FLIT_RESP_RANGE];
    // CHI-E CompData Resp field is 3 bits at CHIE_DAT_FLIT_RESP_RANGE.
    // Encoding (CHI E.b table 4.10):
    //   3'b010 = UC,     3'b011 = UD (pass-dirty)
    //   3'b110 = SC,     3'b111 = SD (pass-dirty)
    // Bit 0 of Resp = PassDirty.  Earlier the tracker treated every
    // CompData as dirty, collapsing all clean/dirty arrivals into the
    // SD/UD bins.  Parsing the PD bit splits them correctly.
    wire [2:0] dat_resp = RXDATFLIT[`CHIE_DAT_FLIT_RESP_RANGE];
    // CHI E.b CompData Resp field is {PD, state[1:0]} (see
    // CHIE_COMP_RESP_* in chie_defines.v line 900+).  PD lives in
    // bit [2], not bit [0].  Used to identify Pass-Dirty responses
    // for phase classification.
    assign dat_carries_dirty = dat_is_compdata && dat_resp[2];

    // Latch the CompData Resp field so the post-CompAck L1 update can
    // use it directly.  CHI E.b CompData Resp encoding:
    //   010 = UC, 011 = UD, 110 = SC, 111 = SD.
    // last_resp_valid is set when CompData arrives and cleared inside
    // the main TX FSM always_ff (in the AWAIT_COMPACK case) -- kept
    // in one process to avoid multi-driver errors.
    logic [2:0] last_compdata_resp;
    logic       last_resp_valid;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx_phase           <= TX_IDLE;
            tx_write_combined <= 1'b0;
            tx_comp_early      <= 1'b0;
            tx_line            <= '0;
            tx_op              <= TX_NONE;
            tx_compack_dirty   <= 1'b0;
            last_compdata_resp <= 3'b000;
            last_resp_valid    <= 1'b0;
        end
        else begin
            // Latch the read's final-state Resp whenever it arrives, in
            // any phase (covers TX_AWAIT_RSP + TX_AWAIT_COMP for atomics):
            // CompData, or the first of RespSepData / DataSepResp.
            if (dat_is_compdata || dat_is_datasep) begin
                last_compdata_resp <= dat_resp;
                last_resp_valid    <= 1'b1;
            end
            else if (rsp_is_respsep) begin
                last_compdata_resp <= rsp_resp;
                last_resp_valid    <= 1'b1;
            end
            // The L1 state itself (snoop- and completion-driven) is kept
            // per line in l1_map_update at the end of this module.
            unique case (tx_phase)
                TX_IDLE: begin
                    if (TXREQFLITV &&     // not ReqLCrdReturn (link deactivation)
                        TXREQFLIT[`CHIE_REQ_FLIT_OPCODE_RANGE] != `CHIE_REQLCRDRETURN) begin
                        tx_op    <= decode_req_opcode(
                                       TXREQFLIT[`CHIE_REQ_FLIT_OPCODE_RANGE]);
                        tx_line  <= TXREQFLIT[`CHIE_REQ_FLIT_ADDR_RANGE] &
                                    ~CHIE_REQ_ADDR_WIDTH_PARAM'('h3F);
                        tx_phase <= TX_AWAIT_RSP;
                        tx_write_combined <= 1'b0;
                        tx_comp_early     <= 1'b0;
                    end
                end
                TX_AWAIT_RSP: begin
                    // Reads -> CompData; dataless coherent -> Comp;
                    // writes/atomics -> DBIDResp.
                    if (dat_is_compdata) begin
                        tx_phase         <= dat_carries_dirty ?
                                            TX_AWAIT_COMPACK_DIRTY :
                                            TX_AWAIT_COMPACK_CLEAN;
                        tx_compack_dirty <= dat_carries_dirty;
                    end
                    // Separate response: the first of DataSepResp /
                    // RespSepData completes the read's response phase;
                    // CompAck follows (it may precede the remaining beats).
                    else if (dat_is_datasep || rsp_is_respsep) begin
                        automatic logic pd = dat_is_datasep ? dat_resp[2] : rsp_resp[2];
                        tx_phase         <= pd ? TX_AWAIT_COMPACK_DIRTY :
                                                 TX_AWAIT_COMPACK_CLEAN;
                        tx_compack_dirty <= pd;
                    end
                    else if (rsp_is_dbidresp || rsp_is_compdbid) begin
                        tx_phase <= TX_AWAIT_DATA_SEND;
                        tx_write_combined <= rsp_is_compdbid;
                    end
                    else if (rsp_is_comp) begin
                        // Dataless or Evict
                        if (tx_op == TX_EVICT) begin
                            tx_phase <= TX_IDLE;
                            tx_op    <= TX_NONE;
                        end else begin
                            tx_phase <= TX_AWAIT_COMPACK_CLEAN;
                        end
                    end
                end
                TX_AWAIT_DATA_SEND: begin
                    // The REQ retires on its first write-data beat when
                    // the completion is already in: CompDBIDResp
                    // (combined -- no separate Comp follows) or a Comp
                    // that overtook the data on a split write.  Staying
                    // in AWAIT_COMP there would wait for a Comp that
                    // never comes, and the tracker would ignore every
                    // later REQ until some unrelated Comp freed it.
                    if (rsp_is_comp || dat_is_compdata)
                        tx_comp_early <= 1'b1;
                    if (txdat_is_wrdata) begin
                        if (tx_write_combined || tx_comp_early || rsp_is_comp || dat_is_compdata) begin
                            tx_phase      <= TX_IDLE;
                            tx_op         <= TX_NONE;
                            tx_comp_early <= 1'b0;
                        end else begin
                            tx_phase <= TX_AWAIT_COMP;
                        end
                    end
                end
                TX_AWAIT_COMP: begin
                    if (rsp_is_comp || dat_is_compdata) begin
                        // Split writes/atomics complete here; no CompAck.
                        tx_phase    <= TX_IDLE;
                        tx_op       <= TX_NONE;
                    end
                end
                TX_AWAIT_COMPACK_CLEAN, TX_AWAIT_COMPACK_DIRTY: begin
                    // CompAck is RSP opcode 5'h02 (`CHIE_COMPACK).
                    if (TXRSPFLITV &&
                        TXRSPFLIT[`CHIE_RSP_FLIT_OPCODE_RANGE] == 5'h02) begin
                        // The post-CompAck L1 state is set per line in
                        // l1_map_update (completion_state, by TxnID).
                        tx_phase         <= TX_IDLE;
                        tx_op            <= TX_NONE;
                        tx_compack_dirty <= 1'b0;
                        last_resp_valid  <= 1'b0;
                    end
                end
                default: tx_phase <= TX_IDLE;
            endcase
        end
    end

    // ── RX snoop tracking ──────────────────────────────────────────
    // Updates rx_snp_op + rx_resp_owed for race-intersection coverage,
    // and feeds the per-line L1 update (l1_map_update) when the snoop
    // retires, so snoop-driven changes (e.g. UD -> I on SnpMakeInvalid)
    // land on the snooped line.
    //
    // Post-snoop L1 derived from (snoop opcode x current L1 state),
    // mirroring the per-(snp_op x L1) decision table in rnf_fsm.m.
    function automatic l1_state_e snoop_post_state(input rx_snp_op_e op,
                                                   input l1_state_e l1);
        case (op)
            RX_SNPCLEAN: begin
                // Downgrade to SC; if was SD, stay SD-clean = SC
                if (l1 == L1_UD || l1 == L1_UC) snoop_post_state = L1_SC;
                else if (l1 == L1_SD)            snoop_post_state = L1_SC;
                else                             snoop_post_state = l1;
            end
            RX_SNPUNIQUE,
            RX_SNPMAKEINVALID,
            RX_SNPCLEANINVALID:                  snoop_post_state = L1_I;
            RX_SNPSHARED: begin
                // UD/SD pass dirty data (SnpRespData_SC_PD) -> SC; no SD.
                if (l1 == L1_UD || l1 == L1_UC || l1 == L1_SD)
                                                 snoop_post_state = L1_SC;
                else                             snoop_post_state = l1;
            end
            // Snoops outside the Murphi model (the forwarding snoops,
            // SnpOnce, ...): the state the RN-F reports in its response.
            default: case (snp_resp_resp[1:0])
                2'b00:   snoop_post_state = L1_I;
                2'b01:   snoop_post_state = L1_SC;
                // UC/UD kept; passing dirty data (PD) leaves it clean.
                2'b10:   snoop_post_state = snp_resp_resp[2] ? L1_UC :
                                            (l1 == L1_UD ? L1_UD : L1_UC);
                default: snoop_post_state = l1;   // SD: not held by the MESI L1.5
            endcase
        endcase
    endfunction

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_snp_op    <= RX_NONE;
            rx_resp_owed <= 1'b0;
            rx_snp_line  <= '0;
        end
        else begin
            // New snoop arriving.  The SNP Addr field omits address bits
            // [2:0]; rebuild the byte address and take its 64 B line.
            if (RXSNPFLITV && !rx_resp_owed &&   // not SnpLCrdReturn
                RXSNPFLIT[`CHIE_SNP_FLIT_OPCODE_RANGE] != `CHIE_SNPLCRDRETURN) begin
                rx_snp_op    <= decode_snp_opcode(
                                   RXSNPFLIT[`CHIE_SNP_FLIT_OPCODE_RANGE]);
                rx_resp_owed <= 1'b1;
                rx_snp_line  <= CHIE_REQ_ADDR_WIDTH_PARAM'(
                                    {RXSNPFLIT[`CHIE_SNP_FLIT_ADDR_RANGE], 3'b000}) &
                                ~CHIE_REQ_ADDR_WIDTH_PARAM'('h3F);
            end
            // Snoop response (any form, see snoop_retired) -- DUT just
            // retired the snoop; l1_map_update applies the post-snoop state.
            else if (snoop_retired) begin
                rx_snp_op    <= RX_NONE;
                rx_resp_owed <= 1'b0;
                // NB: the L1 update happens in l1_map_update (per line),
                // driven by the snoop_retired pulse.
            end
        end
    end

    // snoop_retired is declared up by the other opcode-decode wires
    // so the TX-FSM always_ff can reference it.

    // ── Per-line L1 inference ──────────────────────────────────────
    // One inferred state per 64 B line; a line never seen is I.
    // Snoop responses update the snooped line, REQ completions the REQ's
    // line (tx_line), each starting from that line's own state.
    //
    // Written with blocking assignments in a clocked block (Questa does
    // not allow non-blocking writes to associative-array elements).  The
    // outputs req_line_l1 / snp_line_l1 are recomputed off l1_map_ver,
    // which is bumped with a NON-blocking assignment, so a covergroup
    // sampling on the same clock edge still sees the state from before
    // that edge -- the same timing the old non-blocking inferred_l1 had.
    l1_state_e   line_l1 [logic [CHIE_REQ_ADDR_WIDTH_PARAM-1:0]];
    int unsigned l1_map_ver;

    function automatic l1_state_e l1_of(input logic [CHIE_REQ_ADDR_WIDTH_PARAM-1:0] line);
        return line_l1.exists(line) ? line_l1[line] : L1_I;
    endfunction

    // ── Outstanding transactions, by TxnID ─────────────────────────
    // The phase FSM above follows one REQ (the Murphi model's scope),
    // but the RN-F can have several in flight -- e.g. a ReadUnique that
    // completes while a WriteBackFull is outstanding.  The per-line state
    // therefore follows every REQ by its TxnID, independent of the FSM:
    //   reads / CleanUnique / MakeUnique : at CompAck (TxnID = the DBID
    //                                      of the completion), from the
    //                                      completion's Resp;
    //   CleanInvalid / Evict (no CompAck): at Comp;
    //   copy-back writes                 : once both the completion and
    //                                      the first write-data beat
    //                                      (TxnID = DBID) are seen;
    //   RetryAck                         : entry dropped (the RN-F
    //                                      re-sends the REQ).
    typedef struct {
        tx_op_e                               op;
        logic [CHIE_REQ_ADDR_WIDTH_PARAM-1:0] line;
        logic [2:0]                           resp;
        bit                                   resp_v;
        bit                                   comp;
        bit                                   data;
        bit                                   nc;    // non-coherent / atomic: no fill
        int unsigned                          gen;   // line_gen of the line at REQ time
    } ot_ent_t;
    ot_ent_t ot   [int];   // by REQ TxnID
    int      dbid2txn [int];   // by DBID handed out in a response
    // Bumped whenever a fill / upgrade commits to the line.  A copy-back
    // only retires the line to I if no fill landed since the copy-back
    // left: the L1.5 evicts the old copy when it sends the WriteBack and
    // may refill the line (e.g. a near AMO sends WriteBackFull and
    // ReadClean back to back) before the WriteBack completes.
    int unsigned line_gen [logic [CHIE_REQ_ADDR_WIDTH_PARAM-1:0]];
    function automatic int unsigned gen_of(input logic [CHIE_REQ_ADDR_WIDTH_PARAM-1:0] line);
        return line_gen.exists(line) ? line_gen[line] : 0;
    endfunction

    wire [6:0] txreq_opcode_w = TXREQFLIT[`CHIE_REQ_FLIT_OPCODE_RANGE];
    wire [4:0] txrsp_opcode_w = TXRSPFLIT[`CHIE_RSP_FLIT_OPCODE_RANGE];
    wire       txreq_is_req   = TXREQFLITV && (txreq_opcode_w != 7'h00);  // not LCrdReturn
    wire       txrsp_is_compack = TXRSPFLITV && (txrsp_opcode_w == `CHIE_COMPACK);
    wire       rsp_is_retry   = RXRSPFLITV && (rsp_opcode_w == `CHIE_RETRYACK);

    // Non-coherent accesses and far atomics: the L1.5 drops its own copy
    // of the line when it sends them (the access goes to Home), and their
    // CompData Resp is not a fill -- the line stays I.
    function automatic bit is_nc_req(input logic [6:0] op);
        return op inside {`CHIE_READNOSNP, `CHIE_WRITENOSNPPTL, `CHIE_WRITENOSNPFULL} ||
               decode_req_opcode(op) inside {TX_ATOMICLOAD, TX_ATOMICSTORE};
    endfunction

    function automatic bit is_copyback(input tx_op_e op);
        return op inside {TX_WRITEBACKFULL, TX_WRITECLEANFUL};
    endfunction

    // Post-CompAck state of a REQ's line: from the final-state Resp
    // (CompData / RespSepData / DataSepResp / Comp; CHIE_COMP_RESP_*
    // encoding {PD, state[1:0]}), else from the request type.
    // ReadUnique, CleanUnique and MakeUnique are only sent for a write
    // (store, near atomic, CBO.zero), which the L1.5 merges into the
    // line right after the completion: the line ends UD (MESI M).
    function automatic l1_state_e completion_state(input ot_ent_t e,
                                                   input l1_state_e cur);
        if (e.nc) return cur;     // already I since the REQ left
        if (e.op == TX_READUNIQUE) return L1_UD;
        if (e.resp_v && !(e.op inside {TX_MAKEUNIQUE, TX_CLEANUNIQUE, TX_CLEANINVALID})) begin
            case (e.resp)
                3'b001: return L1_SC;
                3'b010: return L1_UC;
                3'b110: return L1_UD;
                // 3'b111 (SD_PD) is not a legal final state for any read
                // this RN-F issues (Table 4-5), and the MESI L1.5 would
                // install it as M anyway.
                3'b111: return L1_UD;
                default: return cur;   // I (ReadOnce / ReadNoSnp) -- no change
            endcase
        end
        case (e.op)
            // CleanUnique ends UC (Comp_UC); from I it is UCE (CHI-E.b
            // Table 4-38) -- the L1.5 does not keep a UCE line, it
            // re-reads with ReadUnique, so a lost line stays I.
            TX_CLEANUNIQUE:  return (cur == L1_I) ? L1_I : L1_UD;
            TX_MAKEUNIQUE:   return L1_UD;
            TX_CLEANINVALID: return L1_I;
            default:         return cur;   // CleanShared / others -- no change
        endcase
    endfunction

    always @(posedge clk or negedge rst_n) begin : l1_map_update
        if (!rst_n) begin
            line_l1.delete();
            line_gen.delete();
            ot.delete();
            dbid2txn.delete();
            inferred_l1 <= L1_I;
            l1_map_ver  <= l1_map_ver + 1;
        end
        else begin
            automatic bit        upd = 1'b0;
            automatic l1_state_e ns;
            automatic int        t;
            // Snoop retired: post-state of the snooped line.  A dirty
            // line passes its data to Home and ends SC, never SD (see
            // snoop_post_state and rnf_fsm.m Snp_SnpShared_from_dirty).
            if (snoop_retired) begin
                ns = snoop_post_state(rx_snp_op, l1_of(rx_snp_line));
                line_l1[rx_snp_line] = ns;
                inferred_l1 <= ns;
                upd = 1'b1;
            end

            // CompAck: commit the read / dataless upgrade.
            if (txrsp_is_compack) begin
                automatic int d = int'(TXRSPFLIT[`CHIE_RSP_FLIT_TXNID_RANGE]);
                if (dbid2txn.exists(d) && ot.exists(dbid2txn[d])) begin
                    t  = dbid2txn[d];
                    ns = completion_state(ot[t], l1_of(ot[t].line));
                    line_l1[ot[t].line] = ns;
                    line_gen[ot[t].line] = gen_of(ot[t].line) + 1;
                    inferred_l1 <= ns;
                    upd = 1'b1;
                    ot.delete(t);
                    dbid2txn.delete(d);
                end
            end

            // Write data: the first beat retires a copy-back whose
            // completion is already in.
            if (txdat_is_wrdata) begin
                automatic int d = int'(TXDATFLIT[`CHIE_DAT_FLIT_TXNID_RANGE]);
                if (dbid2txn.exists(d) && ot.exists(dbid2txn[d])) begin
                    t = dbid2txn[d];
                    ot[t].data = 1'b1;
                    if (ot[t].comp) begin
                        if (gen_of(ot[t].line) == ot[t].gen) begin
                            ns = retire_l1(ot[t].op, l1_of(ot[t].line));
                            line_l1[ot[t].line] = ns;
                            inferred_l1 <= ns;
                            upd = 1'b1;
                        end
                        ot.delete(t);
                        dbid2txn.delete(d);
                    end
                end
            end

            // Responses to the RN-F's requests.
            if (RXRSPFLITV &&     // not RespLCrdReturn
                RXRSPFLIT[`CHIE_RSP_FLIT_OPCODE_RANGE] != `CHIE_RSPLCRDRETURN) begin
                t = int'(RXRSPFLIT[`CHIE_RSP_FLIT_TXNID_RANGE]);
                if (ot.exists(t)) begin
                    automatic int d = int'(RXRSPFLIT[`CHIE_RSP_FLIT_DBID_RANGE]);
                    if (rsp_is_retry)
                        ot.delete(t);
                    else if (rsp_is_respsep) begin
                        if (!ot[t].resp_v) begin
                            ot[t].resp = rsp_resp; ot[t].resp_v = 1'b1; dbid2txn[d] = t;
                        end
                    end
                    else if (rsp_opcode_w == `CHIE_DBIDRESP)
                        dbid2txn[d] = t;
                    else if (rsp_opcode_w == `CHIE_COMPDBIDRESP || rsp_is_comp) begin
                        if (rsp_opcode_w == `CHIE_COMPDBIDRESP) dbid2txn[d] = t;
                        ot[t].comp = 1'b1;
                        if (ot[t].op inside {TX_CLEANUNIQUE, TX_MAKEUNIQUE}) begin
                            ot[t].resp = rsp_resp; ot[t].resp_v = 1'b1; dbid2txn[d] = t;
                        end
                        else if (ot[t].op inside {TX_EVICT, TX_CLEANINVALID}) begin
                            ns = (ot[t].op == TX_EVICT) ? retire_l1(TX_EVICT, l1_of(ot[t].line))
                                                         : completion_state(ot[t], l1_of(ot[t].line));
                            line_l1[ot[t].line] = ns;
                            inferred_l1 <= ns;
                            upd = 1'b1;
                            ot.delete(t);
                        end
                        else if (is_copyback(ot[t].op) && ot[t].data) begin
                            if (gen_of(ot[t].line) == ot[t].gen) begin
                                ns = retire_l1(ot[t].op, l1_of(ot[t].line));
                                line_l1[ot[t].line] = ns;
                                inferred_l1 <= ns;
                                upd = 1'b1;
                            end
                            ot.delete(t);
                        end
                        else if (!is_copyback(ot[t].op) && rsp_is_comp &&
                                 !(ot[t].op inside {TX_READCLEAN, TX_READUNIQUE, TX_OTHER}))
                            ot.delete(t);   // atomics / CleanShared: no state change
                    end
                end
            end
            if (dat_is_compdata || dat_is_datasep) begin
                t = int'(RXDATFLIT[`CHIE_DAT_FLIT_TXNID_RANGE]);
                if (ot.exists(t) && !ot[t].resp_v) begin
                    ot[t].resp   = dat_resp;
                    ot[t].resp_v = 1'b1;
                    dbid2txn[int'(RXDATFLIT[`CHIE_DAT_FLIT_DBID_RANGE])] = t;
                end
            end

            // New REQ (after the response handling: a TxnID may be reused
            // on the cycle its previous transaction ends).
            if (txreq_is_req) begin
                automatic ot_ent_t e;
                e.op     = decode_req_opcode(txreq_opcode_w);
                e.line   = TXREQFLIT[`CHIE_REQ_FLIT_ADDR_RANGE] &
                           ~CHIE_REQ_ADDR_WIDTH_PARAM'('h3F);
                e.resp   = '0;
                e.resp_v = 1'b0;
                e.comp   = 1'b0;
                e.data   = 1'b0;
                e.nc     = is_nc_req(txreq_opcode_w);
                e.gen    = gen_of(e.line);
                ot[int'(TXREQFLIT[`CHIE_REQ_FLIT_TXNID_RANGE])] = e;
                if (e.nc && l1_of(e.line) != L1_I) begin
                    line_l1[e.line] = L1_I;
                    inferred_l1 <= L1_I;
                    upd = 1'b1;
                end
            end
            if (upd) l1_map_ver <= l1_map_ver + 1;
        end
    end

    always @(TXREQFLIT or l1_map_ver)
        req_line_l1 = l1_of(TXREQFLIT[`CHIE_REQ_FLIT_ADDR_RANGE] &
                            ~CHIE_REQ_ADDR_WIDTH_PARAM'('h3F));
    always @(rx_snp_line or l1_map_ver)
        snp_line_l1 = l1_of(rx_snp_line);

endmodule
