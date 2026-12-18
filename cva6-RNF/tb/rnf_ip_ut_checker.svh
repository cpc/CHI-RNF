// ============================================================================
// rnf_ip_ut_checker.svh
//
// Directed unit-test infrastructure for rnf_ip_tb.sv.  `include'd INSIDE the
// rnf_ip_tb module (it uses the DUT wires, the do_* CPU-port tasks and the
// u_hnf responder directly), before the main initial block.
//
// Provides:
//   * Flit monitors: every TXREQ / TXRSP / TXDAT flit the DUT emits while a
//     unit test is active is pushed into an ordered queue.
//   * Scripted responder: ut_respond(...) queues the HN-F answer for the
//     next request; one entry is consumed per TXREQ, after the previous
//     transaction's response has fully retired (so arming the next answer
//     can never overwrite a transaction that is still in flight).
//   * Checks: expect_req / expect_rsp / expect_dat / expect_compack /
//     expect_load / expect_quiet.  A failed check is counted and reported,
//     it does not stop the simulation, so one run shows every problem.
//   * ut_finish(): prints exactly one "[UNIT] <name> PASS" or
//     "[UNIT] <name> FAIL (...)" line and ends the simulation.
//   * ut_skip(reason): for a test that cannot apply at this CHI data
//     width; prints "[UNIT] <name> SKIP (reason)" and ends the simulation.
//
// The tests themselves live in rnf_ip_unit_tests.svh.
// ============================================================================

    localparam int          UT_BEAT_BYTES = CHIE_DATA_WIDTH_PARAM / 8;  // bytes per DAT beat
    localparam int          UT_BEATS      = 64 / UT_BEAT_BYTES;         // DAT beats per 64 B line
    localparam int unsigned UT_TIMEOUT    = 3000;                       // cycles, per expect_*

    // ut_oracle_{egress,load}_err_cnt (MEM_ORACLE $error counts) are declared next to the
    // oracle in rnf_ip_tb.sv, which comes before this include.
    bit          ut_active;           // a unit test owns the TB
    string       ut_name;
    int unsigned ut_err_cnt;          // failed checks in this test
    int unsigned ut_check_cnt;        // checks executed (reported on PASS)
    initial begin
        ut_active    = 1'b0;
        ut_name      = "";
        ut_err_cnt   = 0;
        ut_check_cnt = 0;
    end

    // ── Reporting ───────────────────────────────────────────────────
    function automatic void ut_fail(input string msg);
        ut_err_cnt++;
        $display("[%0t] [UNIT] CHECK FAILED (%s): %s", $time, ut_name, msg);
    endfunction

    function automatic void ut_pass(input string msg);
        ut_check_cnt++;
        $display("[%0t] [UNIT] ok: %s", $time, msg);
    endfunction

    function automatic void ut_info(input string msg);
        $display("[%0t] [UNIT] %s", $time, msg);
    endfunction

    // ── Opcode names (for readable logs) ────────────────────────────
    function automatic string ut_req_name(input logic [6:0] op);
        case (op)
            `CHIE_READSHARED:       return "ReadShared";
            `CHIE_READCLEAN:        return "ReadClean";
            `CHIE_READNOSNP:        return "ReadNoSnp";
            `CHIE_READUNIQUE:       return "ReadUnique";
            `CHIE_CLEANSHARED:      return "CleanShared";
            `CHIE_CLEANINVALID:     return "CleanInvalid";
            `CHIE_MAKEINVALID:      return "MakeInvalid";
            `CHIE_CLEANUNIQUE:      return "CleanUnique";
            `CHIE_MAKEUNIQUE:       return "MakeUnique";
            `CHIE_EVICT:            return "Evict";
            `CHIE_WRITEEVICTFULL:   return "WriteEvictFull";
            `CHIE_WRITECLEANFULL:   return "WriteCleanFull";
            `CHIE_WRITEUNIQUEPTL:   return "WriteUniquePtl";
            `CHIE_WRITEUNIQUEFULL:  return "WriteUniqueFull";
            `CHIE_WRITEBACKPTL:     return "WriteBackPtl";
            `CHIE_WRITEBACKFULL:    return "WriteBackFull";
            `CHIE_WRITENOSNPPTL:    return "WriteNoSnpPtl";
            `CHIE_WRITENOSNPFULL:   return "WriteNoSnpFull";
            `CHIE_ATOMICLOAD_ADD:   return "AtomicLoad_ADD";
            `CHIE_ATOMICLOAD_CLR:   return "AtomicLoad_CLR";
            `CHIE_ATOMICLOAD_EOR:   return "AtomicLoad_EOR";
            `CHIE_ATOMICLOAD_SET:   return "AtomicLoad_SET";
            `CHIE_ATOMICLOAD_SMAX:  return "AtomicLoad_SMAX";
            `CHIE_ATOMICLOAD_SMIN:  return "AtomicLoad_SMIN";
            `CHIE_ATOMICLOAD_UMAX:  return "AtomicLoad_UMAX";
            `CHIE_ATOMICLOAD_UMIN:  return "AtomicLoad_UMIN";
            `CHIE_ATOMICSWAP:       return "AtomicSwap";
            `CHIE_ATOMICCOMPARE:    return "AtomicCompare";
            `CHIE_READPREFERUNIQUE: return "ReadPreferUnique";
            default:                return $sformatf("REQ_0x%02h", op);
        endcase
    endfunction

    function automatic string ut_rsp_name(input logic [4:0] op);
        case (op)
            `CHIE_SNPRESP:      return "SnpResp";
            `CHIE_COMPACK:      return "CompAck";
            `CHIE_RETRYACK:     return "RetryAck";
            `CHIE_COMP:         return "Comp";
            `CHIE_COMPDBIDRESP: return "CompDBIDResp";
            `CHIE_DBIDRESP:     return "DBIDResp";
            `CHIE_PCRDGRANT:    return "PCrdGrant";
            `CHIE_SNPRESPFWDED: return "SnpRespFwded";
            default:            return $sformatf("RSP_0x%02h", op);
        endcase
    endfunction

    function automatic string ut_dat_name(input logic [3:0] op);
        case (op)
            `CHIE_SNPRESPDATA:       return "SnpRespData";
            `CHIE_COPYBACKWRDATA:    return "CopyBackWrData";
            `CHIE_NONCOPYBACKWRDATA: return "NonCopyBackWrData";
            `CHIE_COMPDATA:          return "CompData";
            `CHIE_SNPRESPDATAPTL:    return "SnpRespDataPtl";
            `CHIE_SNPRESPDATAFWDED:  return "SnpRespDataFwded";
            `CHIE_NCBWRDATACOMPACK:  return "NCBWrDataCompAck";
            default:                 return $sformatf("DAT_0x%01h", op);
        endcase
    endfunction

    // ── Flit monitors ───────────────────────────────────────────────
    typedef struct {
        time         t;
        logic [6:0]  opcode;
        logic [39:0] addr;
        logic [11:0] txnid;
        logic        allowretry;
        logic [7:0]  pcrdtype;
        logic        expcompack;
        logic        excl;
        logic [1:0]  order;
        logic [3:0]  memattr;      // {Allocate, Cacheable, Device, EWA}
        logic [2:0]  size;
        logic        snpattr;
    } ut_req_t;

    typedef struct {
        time         t;
        logic [4:0]  opcode;
        logic [11:0] txnid;
        logic [2:0]  resp;
        logic [2:0]  fwdstate;
        logic [CHIE_NID_WIDTH_PARAM-1:0] tgtid;
    } ut_rsp_t;

    typedef struct {
        time                                t;
        logic [3:0]                         opcode;
        logic [11:0]                        txnid;
        logic [2:0]                         resp;
        logic [1:0]                         dataid;
        logic [CHIE_DATA_WIDTH_PARAM-1:0]   data;
        logic [UT_BEAT_BYTES-1:0]           be;
        logic [CHIE_NID_WIDTH_PARAM-1:0]    tgtid;
        logic [CHIE_NID_WIDTH_PARAM-1:0]    homenid;
        logic [11:0]                        dbid;
        logic [3:0]                         fwdstate;   // FwdState (SnpRespDataFwded) / DataSource
    } ut_dat_t;

    ut_req_t ut_req_q[$];
    ut_rsp_t ut_rsp_q[$];
    ut_dat_t ut_dat_q[$];
    ut_req_t ut_pcrdret_q[$];   // PCrdReturn flits (kept apart from ut_req_q:
                                // they get no answer and are not ordered
                                // against the REQs, see expect_pcrdreturn)

    // ── Always-on REQ field rules (checked on every REQ the DUT sends,
    //    set-up traffic included, not only on the ones a test expects) ──
    // ExpCompAck per CHI-E Table 2-8 (Requester CompAck requirement) for an
    // RN-F: 1 = required, 0 = not permitted, -1 = optional (not checked).
    function automatic int ut_req_expcompack(input logic [6:0] op);
        case (op)
            7'h01, 7'h02, 7'h26, 7'h07,       // ReadShared/Clean/NotSharedDirty/Unique
            7'h4c, 7'h41,                     // ReadPreferUnique, MakeReadUnique
            7'h0b, 7'h0c:                     // CleanUnique, MakeUnique
                return 1;
            7'h08, 7'h27, 7'h09, 7'h0a,       // CleanShared(Persist), CleanInvalid, MakeInvalid
            7'h0d,                            // Evict
            7'h15, 7'h16, 7'h17, 7'h1a, 7'h1b,// WriteEvictFull, WriteClean*, WriteBack*
            7'h28, 7'h29, 7'h2a, 7'h2b, 7'h2c, 7'h2d, 7'h2e, 7'h2f,   // AtomicStore
            7'h30, 7'h31, 7'h32, 7'h33, 7'h34, 7'h35, 7'h36, 7'h37,   // AtomicLoad
            7'h38, 7'h39:                     // AtomicSwap, AtomicCompare
                return 0;
            default:                          // ReadNoSnp, ReadOnce*, WriteUnique,
                return -1;                    // WriteNoSnp: optional
        endcase
    endfunction

    // P-Credits granted by the HN-F (PCrdGrant) and not yet used: a REQ
    // may be sent with AllowRetry=0 only by spending one, with the
    // granted PCrdType; a PCrdReturn gives one back.
    logic [3:0] ut_pcrd_q[$];
    always @(posedge clk) if (rst_n && ut_active && rxrspflitv &&
                              rxrspflit[`CHIE_RSP_FLIT_OPCODE_RANGE] == `CHIE_PCRDGRANT)
        ut_pcrd_q.push_back(rxrspflit[`CHIE_RSP_FLIT_PCRDTYPE_RANGE]);

    function automatic void ut_spend_pcrd(input string what, input logic [3:0] t);
        foreach (ut_pcrd_q[i])
            if (ut_pcrd_q[i] == t) begin
                ut_pcrd_q.delete(i);
                return;
            end
        ut_fail($sformatf("%s with PCrdType=%0d but no such P-Credit was granted", what, t));
    endfunction

    function automatic void ut_check_req_rules(input logic [6:0] op,
                                               input logic       allowretry,
                                               input logic [3:0] pcrdtype,
                                               input logic       expcompack);
        automatic int ack = ut_req_expcompack(op);
        if (ack >= 0 && expcompack !== ack[0])
            ut_fail($sformatf("TXREQ %s: ExpCompAck=%0d, CHI-E Table 2-8 requires %0d",
                              ut_req_name(op), expcompack, ack));
        if (allowretry && pcrdtype != 0)
            ut_fail($sformatf("TXREQ %s: AllowRetry=1 with PCrdType=%0d (must be 0)",
                              ut_req_name(op), pcrdtype));
        if (!allowretry)
            ut_spend_pcrd({"TXREQ ", ut_req_name(op), " AllowRetry=0"}, pcrdtype);
    endfunction

    // CompAck may only follow a Comp, CompData or RespSepData for the
    // transaction -- never DataSepResp alone (CHI-E 2.3.1 / 4.5.1).  The
    // CompAck's TxnID is the DBID of that response.  Counted per DBID
    // from the RX channels (scripted and hand-built responses alike).
    int unsigned ut_rx_comp_seen [logic [11:0]];
    always @(posedge clk) if (rst_n && ut_active) begin
        if (rxrspflitv &&
            (rxrspflit[`CHIE_RSP_FLIT_OPCODE_RANGE] == `CHIE_COMP ||
             rxrspflit[`CHIE_RSP_FLIT_OPCODE_RANGE] == `CHIE_RESPSEPDATA))
            ut_rx_comp_seen[rxrspflit[`CHIE_RSP_FLIT_DBID_RANGE]] = 1;
        if (rxdatflitv && rxdatflit[`CHIE_DAT_FLIT_OPCODE_RANGE] == `CHIE_COMPDATA)
            ut_rx_comp_seen[rxdatflit[`CHIE_DAT_FLIT_DBID_RANGE]] = 1;
    end

    // Data the HN-F side put on RXDAT, in order (lets a test confirm the
    // beat order it asked the responder for).
    typedef struct {
        logic [3:0]  opcode;
        logic [11:0] txnid;
        logic [1:0]  dataid;
    } ut_rxdat_t;
    ut_rxdat_t ut_rx_dat_q[$];
    always @(posedge clk) if (rst_n && ut_active && rxdatflitv) begin
        automatic ut_rxdat_t x;
        x.opcode = rxdatflit[`CHIE_DAT_FLIT_OPCODE_RANGE];
        x.txnid  = rxdatflit[`CHIE_DAT_FLIT_TXNID_RANGE];
        x.dataid = rxdatflit[`CHIE_DAT_FLIT_DATAID_RANGE];
        ut_rx_dat_q.push_back(x);
    end

    function automatic void ut_check_compack_order(input logic [11:0] txnid);
        if (!ut_rx_comp_seen.exists(txnid))
            ut_fail($sformatf("CompAck TxnID=0x%03h sent before any Comp / CompData / RespSepData with that DBID",
                              txnid));
        else
            ut_rx_comp_seen.delete(txnid);
    endfunction

    // L-credit returns the RN-F sent (link deactivation): 0 REQ, 1 RSP,
    // 2 DAT.  They are link-layer flits, not protocol messages, so they
    // are counted here and kept out of the TXRSP / TXDAT queues.
    int unsigned ut_lcrdret_cnt [3];
    initial foreach (ut_lcrdret_cnt[i]) ut_lcrdret_cnt[i] = 0;
    always @(posedge clk) if (rst_n && ut_active) begin
        if (txreqflitv && txreqflit[`CHIE_REQ_FLIT_OPCODE_RANGE] == `CHIE_REQLCRDRETURN) ut_lcrdret_cnt[0]++;
        if (txrspflitv && txrspflit[`CHIE_RSP_FLIT_OPCODE_RANGE] == `CHIE_RSPLCRDRETURN) ut_lcrdret_cnt[1]++;
        if (txdatflitv && txdatflit[`CHIE_DAT_FLIT_OPCODE_RANGE] == `CHIE_DATLCRDRETURN) ut_lcrdret_cnt[2]++;
    end

    // Blocking pushes: Questa rejects NBAs to queue elements.  TB-only.
    always @(posedge clk) if (rst_n && ut_active) begin : ut_flit_monitor
        if (txreqflitv && txreqflit[`CHIE_REQ_FLIT_OPCODE_RANGE] == `CHIE_PCRDRETURN) begin
            automatic ut_req_t r;
            r.t          = $time;
            r.opcode     = txreqflit[`CHIE_REQ_FLIT_OPCODE_RANGE];
            r.addr       = 40'(txreqflit[`CHIE_REQ_FLIT_ADDR_RANGE]);
            r.txnid      = txreqflit[`CHIE_REQ_FLIT_TXNID_RANGE];
            r.allowretry = txreqflit[`CHIE_REQ_FLIT_ALLOWRETRY_RANGE];
            r.pcrdtype   = txreqflit[`CHIE_REQ_FLIT_PCRDTYPE_RANGE];
            r.expcompack = txreqflit[`CHIE_REQ_FLIT_EXPCOMPACK_RANGE];
            r.excl       = txreqflit[`CHIE_REQ_FLIT_EXCL_RANGE];
            ut_pcrdret_q.push_back(r);
            ut_spend_pcrd("PCrdReturn", r.pcrdtype);
            ut_info($sformatf("  TXREQ %-16s pcrdtype=%0d", "PCrdReturn", r.pcrdtype));
        end
        if (txreqflitv && !ut_is_credit_return(txreqflit[`CHIE_REQ_FLIT_OPCODE_RANGE])) begin
            automatic ut_req_t r;
            r.t          = $time;
            r.opcode     = txreqflit[`CHIE_REQ_FLIT_OPCODE_RANGE];
            r.addr       = 40'(txreqflit[`CHIE_REQ_FLIT_ADDR_RANGE]);   // 44-bit field, 40-bit PA
            r.txnid      = txreqflit[`CHIE_REQ_FLIT_TXNID_RANGE];
            r.allowretry = txreqflit[`CHIE_REQ_FLIT_ALLOWRETRY_RANGE];
            r.pcrdtype   = txreqflit[`CHIE_REQ_FLIT_PCRDTYPE_RANGE];
            r.expcompack = txreqflit[`CHIE_REQ_FLIT_EXPCOMPACK_RANGE];
            r.excl       = txreqflit[`CHIE_REQ_FLIT_EXCL_RANGE];
            r.order      = txreqflit[`CHIE_REQ_FLIT_ORDER_RANGE];
            r.memattr    = txreqflit[`CHIE_REQ_FLIT_MEMATTR_RANGE];
            r.size       = txreqflit[`CHIE_REQ_FLIT_SIZE_RANGE];
            r.snpattr    = txreqflit[`CHIE_REQ_FLIT_SNPATTR_RANGE];
            ut_req_q.push_back(r);
            ut_check_req_rules(r.opcode, r.allowretry, r.pcrdtype, r.expcompack);
            ut_info($sformatf("  TXREQ %-16s addr=0x%010h txnid=0x%03h allowretry=%0d pcrdtype=%0d expcompack=%0d excl=%0d",
                              ut_req_name(r.opcode), r.addr, r.txnid,
                              r.allowretry, r.pcrdtype, r.expcompack, r.excl));
        end
        if (txrspflitv && txrspflit[`CHIE_RSP_FLIT_OPCODE_RANGE] != `CHIE_RSPLCRDRETURN) begin
            automatic ut_rsp_t s;
            s.t        = $time;
            s.opcode   = txrspflit[`CHIE_RSP_FLIT_OPCODE_RANGE];
            s.txnid    = txrspflit[`CHIE_RSP_FLIT_TXNID_RANGE];
            s.resp     = txrspflit[`CHIE_RSP_FLIT_RESP_RANGE];
            s.fwdstate = txrspflit[`CHIE_RSP_FLIT_FWDSTATE_RANGE];
            s.tgtid    = txrspflit[`CHIE_RSP_FLIT_TGTID_RANGE];
            ut_rsp_q.push_back(s);
            ut_info($sformatf("  TXRSP %-16s txnid=0x%03h resp=%03b fwdstate=%03b tgtid=%0d",
                              ut_rsp_name(s.opcode), s.txnid, s.resp, s.fwdstate, s.tgtid));
            if (s.opcode == `CHIE_COMPACK) ut_check_compack_order(s.txnid);
        end
        if (txdatflitv && txdatflit[`CHIE_DAT_FLIT_OPCODE_RANGE] != `CHIE_DATLCRDRETURN) begin
            automatic ut_dat_t d;
            d.t      = $time;
            d.opcode = txdatflit[`CHIE_DAT_FLIT_OPCODE_RANGE];
            d.txnid  = txdatflit[`CHIE_DAT_FLIT_TXNID_RANGE];
            d.resp   = txdatflit[`CHIE_DAT_FLIT_RESP_RANGE];
            d.dataid = txdatflit[`CHIE_DAT_FLIT_DATAID_RANGE];
            d.data   = txdatflit[`CHIE_DAT_FLIT_DATA_RANGE];
            d.be       = txdatflit[`CHIE_DAT_FLIT_BE_RANGE];
            d.tgtid    = txdatflit[`CHIE_DAT_FLIT_TGTID_RANGE];
            d.homenid  = txdatflit[`CHIE_DAT_FLIT_HOMENID_RANGE];
            d.dbid     = txdatflit[`CHIE_DAT_FLIT_DBID_RANGE];
            d.fwdstate = txdatflit[`CHIE_DAT_FLIT_FWDSTATE_RANGE];
            ut_dat_q.push_back(d);
            ut_info($sformatf("  TXDAT %-16s txnid=0x%03h resp=%03b dataid=%0d be=0x%h tgtid=%0d",
                              ut_dat_name(d.opcode), d.txnid, d.resp, d.dataid, d.be, d.tgtid));
        end
    end

    // Every CPU load / atomic accepted by the L1.5 must get exactly one
    // data return (checked in ut_finish).
    int unsigned ut_cpu_ld_cnt  = 0;
    int unsigned ut_cpu_ret_cnt = 0;
    always @(posedge clk) if (rst_n && ut_active) begin
        if (transducer_l15_val && l15_transducer_header_ack &&
            (transducer_l15_rqtype == `PCX_REQTYPE_LOAD ||
             transducer_l15_rqtype == `PCX_REQTYPE_AMO) &&
            !transducer_l15_invalidate_cacheline && !transducer_l15_prefetch)
            ut_cpu_ld_cnt++;
        if (l15_transducer_val && transducer_l15_req_ack &&
            (l15_transducer_returntype == `CPX_RESTYPE_LOAD ||
             l15_transducer_returntype == `CPX_RESTYPE_ATOMIC_RES))
            ut_cpu_ret_cnt++;
    end

    // Last value returned to the CPU port (load, atomic result or
    // instruction fill).
    bit                           ut_ret_valid;
    logic [3:0]                   ut_ret_type;
    logic [`L1_MAX_LINE_WIDTH-1:0] ut_ret_data;
    initial      ut_ret_valid = 1'b0;
    always @(posedge clk) if (rst_n && ut_active && l15_transducer_val && transducer_l15_req_ack &&
                              (l15_transducer_returntype == `CPX_RESTYPE_LOAD ||
                               l15_transducer_returntype == `CPX_RESTYPE_ATOMIC_RES ||
                               l15_transducer_returntype == `CPX_RESTYPE_IFILL1)) begin
        ut_ret_valid = 1'b1;
        ut_ret_type  = l15_transducer_returntype;
        ut_ret_data  = l15_transducer_data;
    end

    // ── RX link credits (independent of the responder's own count) ──
    // A flit on RXRSP / RXDAT / RXSNP needs a link credit the RN-F
    // granted with RX*LCRDV and has not yet seen used.
    int ut_rx_crd [3];      // 0 RSP, 1 DAT, 2 SNP
    initial foreach (ut_rx_crd[i]) ut_rx_crd[i] = 0;
    always @(posedge clk) if (rst_n) begin : ut_rx_credit_monitor
        automatic bit    g[3]  = '{rxrsplcrdv, rxdatlcrdv, rxsnplcrdv};
        automatic bit    v[3]  = '{rxrspflitv, rxdatflitv, rxsnpflitv};
        automatic string ch[3] = '{"RXRSP", "RXDAT", "RXSNP"};
        for (int i = 0; i < 3; i++) begin
            if (v[i] && ut_rx_crd[i] <= 0 && ut_active)
                ut_fail($sformatf("%s flit sent without a link credit", ch[i]));
            ut_rx_crd[i] += (g[i] ? 1 : 0) - (v[i] ? 1 : 0);
        end
    end

    // ── Scripted HN-F responses ─────────────────────────────────────
    typedef enum {
        UT_COMPDATA_UC,
        UT_COMPDATA_SC,
        UT_COMPDATA_UD_PD,
        UT_COMPDATA_SD_PD,
        UT_COMP,                 // Comp, Resp=I
        UT_COMP_UC,              // Comp, Resp=UC  (CleanUnique / MakeUnique)
        UT_COMPDBIDRESP,         // CopyBack writes
        UT_DBIDRESP_COMP,        // WriteNoSnp / WriteUnique (split)
        UT_DBIDRESP_COMPDATA,    // AtomicLoad / AtomicSwap
        UT_RETRYACK,             // RetryAck followed by PCrdGrant
        UT_HOLD                  // no answer: the test sends hand-built flits
    } ut_resp_kind_e;

    // Response options (see chi_hnf_responder resp_opt_t).
    localparam logic [1:0] UT_EXOK = 2'b01;                 // RespErr
    localparam logic [1:0] UT_SEP_NONE = 2'd0, UT_SEP_RSP_FIRST = 2'd1, UT_SEP_DAT_FIRST = 2'd2;

    typedef struct {
        ut_resp_kind_e kind;
        logic [511:0]  data;           // full 64 B line image (CompData kinds)
        logic [1:0]    resperr;
        bit            beat_rev;
        logic [1:0]    sep;
    } ut_resp_t;

    ut_resp_t   ut_script_q[$];
    logic [6:0] ut_pend_req_op[$];     // TXREQs not yet given a response

    // Queue the HN-F answer for the next REQ the DUT issues.
    // data: the line image a CompData answer is served from, if the
    // responder's memory does not hold the line yet.
    // resperr / beat_rev / sep: RespErr, reversed CompData beats, and
    // separate response (UT_SEP_RSP_FIRST / UT_SEP_DAT_FIRST, CompData kinds).
    function automatic void ut_respond(input ut_resp_kind_e kind,
                                       input logic [511:0]  data     = '0,
                                       input logic [1:0]    resperr  = 2'b00,
                                       input bit            beat_rev = 1'b0,
                                       input logic [1:0]    sep      = UT_SEP_NONE);
        ut_resp_t r;
        r.kind     = kind;
        r.data     = data;
        r.resperr  = resperr;
        r.beat_rev = beat_rev;
        r.sep      = sep;
        ut_script_q.push_back(r);
    endfunction

    // The harness answers REQs it has seen: arm the head slot.
    task automatic ut_program_response(input ut_resp_t r, input bit head = 1'b1);
        u_hnf.set_next_response_opts(r.resperr, r.beat_rev, r.sep);
        case (r.kind)
            UT_COMPDATA_UC:       u_hnf.set_next_response_compdata_uc(r.data, head);
            UT_COMPDATA_SC:       u_hnf.set_next_response_compdata_sc(r.data, head);
            UT_COMPDATA_UD_PD:    u_hnf.set_next_response_compdata_ud_pd(r.data, head);
            UT_COMPDATA_SD_PD:    u_hnf.set_next_response_compdata_sd_pd(r.data, head);
            UT_COMP:              u_hnf.set_next_response_comp(head);
            UT_COMP_UC:           u_hnf.set_next_response_comp_uc(head);
            UT_COMPDBIDRESP:      u_hnf.set_next_response_compdbidresp(head);
            UT_DBIDRESP_COMP:     u_hnf.set_next_response_dbidresp_then_comp(head);
            UT_DBIDRESP_COMPDATA: u_hnf.set_next_response_dbidresp_then_compdata(r.data, head);
            UT_RETRYACK:          u_hnf.set_next_response_retryack(head);
            UT_HOLD:              u_hnf.set_next_response_hold(head);
        endcase
    endtask

    // ReqLCrdReturn (0x00) / PCrdReturn are credit returns, not requests:
    // they get no answer and must not consume a scripted response.
    function automatic bit ut_is_credit_return(input logic [6:0] op);
        return (op == 7'h00) || (op == `CHIE_PCRDRETURN);
    endfunction

    always @(posedge clk) if (rst_n && ut_active && txreqflitv &&
                              !ut_is_credit_return(txreqflit[`CHIE_REQ_FLIT_OPCODE_RANGE]))
        ut_pend_req_op.push_back(txreqflit[`CHIE_REQ_FLIT_OPCODE_RANGE]);

    // One response per TXREQ, in order.  Waits for the previous response
    // to retire first: the responder has a single directive slot, and
    // re-arming it mid-transaction would change that transaction's answer.
    // A REQ with no scripted entry (e.g. an eviction the test did not
    // plan for) gets the opcode-correct default, so the DUT never wedges;
    // the test's expect_*/expect_quiet checks still see the extra REQ.
    initial begin : ut_scripted_responder
        logic [6:0]  op;
        int unsigned c;
        @(posedge rst_n);
        forever begin
            while (ut_pend_req_op.size() == 0) @(posedge clk);
            op = ut_pend_req_op.pop_front();
            c  = 0;
            while (u_hnf.have_directive && c < UT_TIMEOUT) begin
                @(posedge clk);
                c++;
            end
            if (u_hnf.have_directive)
                ut_fail($sformatf("responder still busy %0d cycles after %s was issued",
                                  UT_TIMEOUT, ut_req_name(op)));
            if (ut_script_q.size() != 0) begin
                ut_program_response(ut_script_q.pop_front());
            end
            else begin
                ut_info($sformatf("  (no scripted response for %s -- using the default)",
                                  ut_req_name(op)));
                u_hnf.set_next_response_opts(2'b00, 1'b0, 2'd0);
                program_default_response(op, 1'b1);
            end
        end
    end

    // ── Checks ──────────────────────────────────────────────────────
    ut_req_t                  ut_last_req;     // set by expect_req / ut_find_req
    ut_rsp_t                  ut_last_rsp;     // set by expect_rsp / ut_find_rsp
    ut_dat_t                  ut_last_dat;     // first beat of the last expect_dat / ut_take_dat
    logic [511:0]             ut_last_line;    // set by expect_dat: assembled line bytes
    logic [63:0]              ut_last_line_be; //   and their byte enables
    int unsigned              ut_last_beats;

    // Line address used in REQ comparisons (REQ addr is byte-granular).
    function automatic logic [39:0] ut_line(input logic [39:0] a);
        return a & ~40'h3F;
    endfunction

    // Next REQ must be `opcode` to the line of `addr`.  allowretry / pcrdtype
    // are only checked when >= 0.
    task automatic expect_req(input logic [6:0]  opcode,
                              input logic [39:0] addr,
                              input int          allowretry = -1,
                              input int          pcrdtype   = -1,
                              input int unsigned timeout    = UT_TIMEOUT);
        int unsigned c = 0;
        while (ut_req_q.size() == 0 && c < timeout) begin @(posedge clk); c++; end
        if (ut_req_q.size() == 0) begin
            ut_fail($sformatf("expected TXREQ %s to 0x%010h, none issued in %0d cycles",
                              ut_req_name(opcode), addr, timeout));
            return;
        end
        ut_last_req = ut_req_q.pop_front();
        if (ut_last_req.opcode !== opcode || ut_line(ut_last_req.addr) !== ut_line(addr)) begin
            ut_fail($sformatf("expected TXREQ %s to line 0x%010h, got %s to 0x%010h",
                              ut_req_name(opcode), ut_line(addr),
                              ut_req_name(ut_last_req.opcode), ut_last_req.addr));
            return;
        end
        if (allowretry >= 0 && ut_last_req.allowretry !== allowretry[0]) begin
            ut_fail($sformatf("%s: expected AllowRetry=%0d, got %0d",
                              ut_req_name(opcode), allowretry, ut_last_req.allowretry));
            return;
        end
        if (pcrdtype >= 0 && ut_last_req.pcrdtype !== pcrdtype[7:0]) begin
            ut_fail($sformatf("%s: expected PCrdType=%0d, got %0d",
                              ut_req_name(opcode), pcrdtype, ut_last_req.pcrdtype));
            return;
        end
        ut_pass($sformatf("TXREQ %s to 0x%010h", ut_req_name(opcode), ut_line(addr)));
    endtask

    // A PCrdReturn must be sent with `pcrdtype` (checked when >= 0).  The
    // credit return travels on TXREQ but is not ordered against the
    // requests around it, so it is matched from its own queue.
    task automatic expect_pcrdreturn(input int          pcrdtype = -1,
                                     input int unsigned timeout  = UT_TIMEOUT);
        ut_req_t     r;
        int unsigned c = 0;
        while (ut_pcrdret_q.size() == 0 && c < timeout) begin @(posedge clk); c++; end
        if (ut_pcrdret_q.size() == 0) begin
            ut_fail($sformatf("expected TXREQ PCrdReturn, none sent in %0d cycles", timeout));
            return;
        end
        r = ut_pcrdret_q.pop_front();
        if (pcrdtype >= 0 && r.pcrdtype !== pcrdtype[7:0]) begin
            ut_fail($sformatf("PCrdReturn: expected PCrdType=%0d, got %0d", pcrdtype, r.pcrdtype));
            return;
        end
        ut_pass($sformatf("TXREQ PCrdReturn pcrdtype=%0d", r.pcrdtype));
    endtask

    // Search (rather than pop in order) for a REQ: for scenarios that also
    // generate incidental traffic, such as eviction by same-set loads.
    task automatic ut_find_req(input logic [6:0]  opcode,
                               input logic [39:0] addr,
                               input int unsigned timeout = UT_TIMEOUT);
        int unsigned c = 0;
        forever begin
            foreach (ut_req_q[i])
                if (ut_req_q[i].opcode === opcode &&
                    ut_line(ut_req_q[i].addr) === ut_line(addr)) begin
                    ut_last_req = ut_req_q[i];
                    ut_req_q.delete(i);
                    ut_pass($sformatf("TXREQ %s to 0x%010h (found)",
                                      ut_req_name(opcode), ut_line(addr)));
                    return;
                end
            if (c >= timeout) break;
            @(posedge clk);
            c++;
        end
        ut_fail($sformatf("expected TXREQ %s to 0x%010h, not issued in %0d cycles",
                          ut_req_name(opcode), ut_line(addr), timeout));
    endtask

    // Wait until a DAT flit with `txnid` is queued, then drop the flits in
    // front of it, so the next expect_dat sees that message first.
    task automatic ut_skip_dat_until(input logic [11:0] txnid,
                                     input int unsigned timeout = UT_TIMEOUT);
        int unsigned c = 0;
        bit          seen = 1'b0;
        while (!seen && c < timeout) begin
            foreach (ut_dat_q[i]) if (ut_dat_q[i].txnid === txnid) seen = 1'b1;
            if (!seen) begin @(posedge clk); c++; end
        end
        if (seen)
            while (ut_dat_q[0].txnid !== txnid) void'(ut_dat_q.pop_front());
    endtask

    // Next RSP must be `opcode`; resp / txnid are only checked when >= 0.
    task automatic expect_rsp(input logic [4:0]  opcode,
                              input int          resp    = -1,
                              input int          txnid   = -1,
                              input int unsigned timeout = UT_TIMEOUT);
        ut_rsp_t     s;
        int unsigned c = 0;
        while (ut_rsp_q.size() == 0 && c < timeout) begin @(posedge clk); c++; end
        if (ut_rsp_q.size() == 0) begin
            ut_fail($sformatf("expected TXRSP %s, none sent in %0d cycles",
                              ut_rsp_name(opcode), timeout));
            return;
        end
        s = ut_rsp_q.pop_front();
        ut_last_rsp = s;
        if (s.opcode !== opcode) begin
            ut_fail($sformatf("expected TXRSP %s, got %s (resp=%03b txnid=0x%03h)",
                              ut_rsp_name(opcode), ut_rsp_name(s.opcode), s.resp, s.txnid));
            return;
        end
        if (resp >= 0 && s.resp !== resp[2:0]) begin
            ut_fail($sformatf("TXRSP %s: expected Resp=%03b, got %03b",
                              ut_rsp_name(opcode), resp[2:0], s.resp));
            return;
        end
        if (txnid >= 0 && s.txnid !== txnid[11:0]) begin
            ut_fail($sformatf("TXRSP %s: expected TxnID=0x%03h, got 0x%03h",
                              ut_rsp_name(opcode), txnid[11:0], s.txnid));
            return;
        end
        ut_pass($sformatf("TXRSP %s resp=%03b", ut_rsp_name(opcode), s.resp));
    endtask

    // CompAck is owed exactly when the REQ had ExpCompAck=1.  The
    // responder uses the REQ's TxnID as DBID, so the CompAck carries it.
    task automatic expect_compack(input ut_req_t r);
        if (r.expcompack)
            expect_rsp(`CHIE_COMPACK, -1, r.txnid);
    endtask

    // Next DAT message must be `opcode`.  Collects every beat of that
    // message (same opcode + TxnID) into ut_last_line / ut_last_line_be.
    // full_line=1 requires all UT_BEATS beats.
    task automatic expect_dat(input logic [3:0]  opcode,
                              input int          resp      = -1,
                              input int          txnid     = -1,
                              input bit          full_line = 1'b1,
                              input int unsigned timeout   = UT_TIMEOUT);
        ut_dat_t     d;
        int unsigned c = 0;
        int          base;
        ut_last_line    = '0;
        ut_last_line_be = '0;
        ut_last_beats   = 0;
        while (ut_dat_q.size() == 0 && c < timeout) begin @(posedge clk); c++; end
        if (ut_dat_q.size() == 0) begin
            ut_fail($sformatf("expected TXDAT %s, none sent in %0d cycles",
                              ut_dat_name(opcode), timeout));
            return;
        end
        d = ut_dat_q.pop_front();
        ut_last_dat = d;
        if (d.opcode !== opcode) begin
            ut_fail($sformatf("expected TXDAT %s, got %s (resp=%03b txnid=0x%03h)",
                              ut_dat_name(opcode), ut_dat_name(d.opcode), d.resp, d.txnid));
            return;
        end
        if (resp >= 0 && d.resp !== resp[2:0]) begin
            ut_fail($sformatf("TXDAT %s: expected Resp=%03b, got %03b",
                              ut_dat_name(opcode), resp[2:0], d.resp));
            return;
        end
        if (txnid >= 0 && d.txnid !== txnid[11:0]) begin
            ut_fail($sformatf("TXDAT %s: expected TxnID=0x%03h, got 0x%03h",
                              ut_dat_name(opcode), txnid[11:0], d.txnid));
            return;
        end
        // Gather the remaining beats of this message.
        forever begin
            base = d.dataid * 16;                 // DataID counts 16 B chunks
            for (int i = 0; i < UT_BEAT_BYTES; i++) begin
                ut_last_line[8*(base + i) +: 8] = d.data[8*i +: 8];
                ut_last_line_be[base + i]       = d.be[i];
            end
            ut_last_beats++;
            if (ut_last_beats >= UT_BEATS) break;
            c = 0;
            while (ut_dat_q.size() == 0 && c < 200) begin @(posedge clk); c++; end
            if (ut_dat_q.size() == 0 ||
                ut_dat_q[0].opcode !== opcode || ut_dat_q[0].txnid !== d.txnid) break;
            d = ut_dat_q.pop_front();
        end
        if (full_line && ut_last_beats != UT_BEATS) begin
            ut_fail($sformatf("TXDAT %s: expected %0d beats, got %0d",
                              ut_dat_name(opcode), UT_BEATS, ut_last_beats));
            return;
        end
        if (full_line && !(&ut_last_line_be)) begin
            ut_fail($sformatf("TXDAT %s: full-line data with byte enables 0x%016h (expected all set)",
                              ut_dat_name(opcode), ut_last_line_be));
            return;
        end
        ut_pass($sformatf("TXDAT %s resp=%03b (%0d beat%s)", ut_dat_name(opcode),
                          d.resp, ut_last_beats, ut_last_beats == 1 ? "" : "s"));
    endtask

    // Search (rather than pop in order) for an RSP with `opcode` and
    // `txnid`: for responses whose order against each other is not fixed
    // (e.g. the CompAcks of two interleaved transactions).
    task automatic ut_find_rsp(input logic [4:0]  opcode,
                               input logic [11:0] txnid,
                               input int unsigned timeout = UT_TIMEOUT);
        int unsigned c = 0;
        forever begin
            foreach (ut_rsp_q[i])
                if (ut_rsp_q[i].opcode === opcode && ut_rsp_q[i].txnid === txnid) begin
                    ut_last_rsp = ut_rsp_q[i];
                    ut_rsp_q.delete(i);
                    ut_pass($sformatf("TXRSP %s txnid=0x%03h resp=%03b (found)",
                                      ut_rsp_name(opcode), txnid, ut_last_rsp.resp));
                    return;
                end
            if (c >= timeout) break;
            @(posedge clk);
            c++;
        end
        ut_fail($sformatf("expected TXRSP %s txnid=0x%03h, not sent in %0d cycles",
                          ut_rsp_name(opcode), txnid, timeout));
    endtask

    // Take the DAT message with `txnid` (all its beats, wherever they are
    // in the queue).  Fills ut_last_dat / ut_last_line / ut_last_line_be /
    // ut_last_beats like expect_dat; returns 0 if none arrives.
    task automatic ut_take_dat(input  logic [11:0] txnid,
                               output bit          found,
                               input  int unsigned timeout = UT_TIMEOUT);
        int unsigned c = 0;
        int          idx;
        found           = 1'b0;
        ut_last_line    = '0;
        ut_last_line_be = '0;
        ut_last_beats   = 0;
        forever begin
            idx = -1;
            foreach (ut_dat_q[i])
                if (idx < 0 && ut_dat_q[i].txnid === txnid &&
                    (ut_last_beats == 0 || ut_dat_q[i].opcode === ut_last_dat.opcode))
                    idx = i;
            if (idx >= 0) begin
                automatic ut_dat_t d    = ut_dat_q[idx];
                automatic int      base = d.dataid * 16;
                ut_dat_q.delete(idx);
                if (ut_last_beats == 0) ut_last_dat = d;
                for (int i = 0; i < UT_BEAT_BYTES; i++) begin
                    ut_last_line[8*(base + i) +: 8] = d.data[8*i +: 8];
                    ut_last_line_be[base + i]       = d.be[i];
                end
                ut_last_beats++;
                found = 1'b1;
                c = 0;
                if (ut_last_beats >= UT_BEATS) return;
                continue;
            end
            if (found ? (c >= 200) : (c >= timeout)) return;
            @(posedge clk);
            c++;
        end
    endtask

    // Compare one flit field; `what` names it in the log.
    function automatic void ut_expect_field(input string what, input logic [11:0] got,
                                            input logic [11:0] exp);
        if (got !== exp)
            ut_fail($sformatf("%s: expected 0x%0h, got 0x%0h", what, exp, got));
        else
            ut_pass($sformatf("%s = 0x%0h", what, got));
    endfunction

    // The last gathered DAT message must be a full line equal to `line`.
    function automatic void ut_expect_line(input string what, input logic [511:0] line);
        if (ut_last_beats != UT_BEATS || !(&ut_last_line_be))
            ut_fail($sformatf("%s: %0d beat(s), byte enables 0x%016h -- expected a full line",
                              what, ut_last_beats, ut_last_line_be));
        else if (ut_last_line !== line)
            ut_fail($sformatf("%s: line data mismatch\n      got      %0h\n      expected %0h",
                              what, ut_last_line, line));
        else
            ut_pass($sformatf("%s: full line, data match", what));
    endfunction

    // 8 bytes at line offset `off` of the last expect_dat message.
    task automatic expect_dat_word(input int off, input logic [63:0] exp);
        logic [63:0] got = ut_last_line[8*off +: 64];
        if (got !== exp)
            ut_fail($sformatf("data at line offset %0d: expected 0x%016h, got 0x%016h",
                              off, exp, got));
        else
            ut_pass($sformatf("data at line offset %0d = 0x%016h", off, got));
    endtask

    // Compare the 8 B word at `addr` returned on the CPU port (little-
    // endian; layout per l15_ret_word in rnf_ip_tb.sv).  nc=1 for a
    // non-cacheable load, which returns only that word, in bits [63:0].
    function automatic void ut_check_ret(input logic [39:0] addr,
                                         input logic [63:0] exp,
                                         input string       what,
                                         input bit          nc = 1'b0);
        logic [63:0] got;
        if (!ut_ret_valid) begin
            ut_fail($sformatf("%s 0x%010h: no data returned to the CPU port", what, addr));
            return;
        end
        got = l15_ret_word(ut_ret_data, addr, nc);
        if (got !== exp)
            ut_fail($sformatf("%s 0x%010h: expected 0x%016h, got 0x%016h",
                              what, addr, exp, got));
        else
            ut_pass($sformatf("%s 0x%010h returned 0x%016h", what, addr, got));
    endfunction

    task automatic expect_load(input logic [39:0] addr, input logic [63:0] exp);
        ut_ret_valid = 1'b0;
        do_load(addr);
        repeat (2) @(posedge clk);
        ut_check_ret(addr, exp, "load");
    endtask

    // After `cycles` more cycles, no flit may be waiting that the earlier
    // checks did not consume: everything since the last expect_* -- e.g. a
    // load that should have hit -- produced no CHI traffic.
    task automatic expect_quiet(input int unsigned cycles, input string why);
        repeat (cycles) @(posedge clk);
        if (ut_req_q.size() != 0 || ut_rsp_q.size() != 0 || ut_dat_q.size() != 0) begin
            ut_fail($sformatf("%s: expected no CHI traffic, saw %0d REQ / %0d RSP / %0d DAT",
                              why, ut_req_q.size(), ut_rsp_q.size(), ut_dat_q.size()));
            if (ut_req_q.size() != 0)
                ut_fail($sformatf("  first unexpected TXREQ: %s to 0x%010h",
                                  ut_req_name(ut_req_q[0].opcode), ut_req_q[0].addr));
            ut_clear_queues();      // reported once, not again by ut_finish
        end
        else
            ut_pass($sformatf("no CHI traffic (%s)", why));
    endtask

    function automatic void ut_clear_queues();
        ut_req_q.delete();
        ut_rsp_q.delete();
        ut_dat_q.delete();
        ut_pcrdret_q.delete();
    endfunction

    // ── Test lifetime ───────────────────────────────────────────────
    task automatic ut_begin(input string name);
        ut_name    = name;
        ut_active  = 1'b1;
        // This harness answers every REQ itself; the vector-sweep
        // auto-responder must not race it for the directive slot.
        g_auto_response_en = 1'b0;
        ut_clear_queues();
        ut_script_q.delete();
        ut_info($sformatf("=== %s start ===", name));
    endtask

    // The test does not apply at this CHI data width (e.g. reversed beat
    // order with a single-beat line): report SKIP and end the simulation.
    task automatic ut_skip(input string reason);
        $display("[%0t] [UNIT] %s SKIP (%s)", $time, ut_name, reason);
        $finish;
    endtask

    // Settle, flag any flit no check consumed, report, end the simulation.
    task automatic ut_finish();
        int unsigned total, oracle;
        repeat (300) @(posedge clk);
        foreach (ut_req_q[i])
            ut_fail($sformatf("unexpected TXREQ %s to 0x%010h",
                              ut_req_name(ut_req_q[i].opcode), ut_req_q[i].addr));
        foreach (ut_rsp_q[i])
            ut_fail($sformatf("unexpected TXRSP %s resp=%03b",
                              ut_rsp_name(ut_rsp_q[i].opcode), ut_rsp_q[i].resp));
        foreach (ut_dat_q[i])
            ut_fail($sformatf("unexpected TXDAT %s resp=%03b",
                              ut_dat_name(ut_dat_q[i].opcode), ut_dat_q[i].resp));
        foreach (ut_pcrdret_q[i])
            ut_fail($sformatf("unexpected TXREQ PCrdReturn pcrdtype=%0d", ut_pcrdret_q[i].pcrdtype));
        if (ut_script_q.size() != 0)
            ut_fail($sformatf("%0d scripted response(s) were never used", ut_script_q.size()));
        if (ut_cpu_ret_cnt != ut_cpu_ld_cnt)
            ut_fail($sformatf("%0d CPU load/atomic request(s), %0d data return(s)",
                              ut_cpu_ld_cnt, ut_cpu_ret_cnt));
        if (ut_pcrd_q.size() != 0)
            ut_fail($sformatf("%0d granted P-Credit(s) neither used nor returned (PCrdReturn)",
                              ut_pcrd_q.size()));
        oracle = ut_oracle_egress_err_cnt + ut_oracle_load_err_cnt;
        total  = ut_err_cnt + oracle;
        if (total == 0)
            $display("[%0t] [UNIT] %s PASS (%0d checks)", $time, ut_name, ut_check_cnt);
        else
            $display("[%0t] [UNIT] %s FAIL (%0d failed checks, %0d MEM_ORACLE errors)",
                     $time, ut_name, ut_err_cnt, oracle);
        $finish;
    endtask
