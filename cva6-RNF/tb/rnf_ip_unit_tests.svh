// ============================================================================
// rnf_ip_unit_tests.svh
//
// Directed RN-F unit tests for rnf_ip_tb.sv -- the IP-level counterpart of
// run_unittests.sh (which runs C programs on CVA6 against the VHDL TB).
// `include'd INSIDE the rnf_ip_tb module, after rnf_ip_ut_checker.svh.
//
// Run one test per simulation:   vsim ... work.rnf_ip_tb +UNIT_TEST=<name>
// List the tests:                vsim ... work.rnf_ip_tb +UNIT_TEST=list
// Runner script:                 cva6-RNF/run_rnf_ip_unittests.sh
//
// Each test owns its addresses, programs every HN-F answer with
// ut_respond(), drives the CPU port with the do_* tasks, and checks the
// CHI flits the RN-F emits plus the data it returns.  It ends with
// ut_finish(), which prints "[UNIT] <name> PASS|FAIL" and calls $finish.
//
// Expected RN-F behaviour (txreq_encoder.v / response_encoder.sv):
//   load miss               -> ReadClean            (ExpCompAck=1)
//   store miss              -> ReadUnique           (ExpCompAck=1)
//   store to a Shared line  -> CleanUnique          (ExpCompAck=1)
//   NC load / NC store      -> ReadNoSnp / WriteNoSnpPtl
//   AMO                     -> AtomicLoad_* / AtomicSwap (no CompAck)
//   dirty-line eviction     -> WriteBackFull + CopyBackWrData_UD_PD
//   snoop on a dirty line   -> SnpRespData_{SC,I}_PD;  SnpMakeInvalid -> SnpResp_I
//   SnpUniqueFwd / SnpCleanFwd -> CompData to FwdNID + SnpResp(Data)Fwded to Home
//   LR / SC                 -> exclusive ReadClean / CleanUnique
// ============================================================================

    // Distinct, recognisable 32 B patterns; the line images UT_LINE_A/B
    // below are built from them.
    localparam logic [255:0] UT_PAT_A = 256'hA0A1A2A3_A4A5A6A7_A8A9AAAB_ACADAEAF_B0B1B2B3_B4B5B6B7_B8B9BABB_BCBDBEBF;
    localparam logic [255:0] UT_PAT_B = 256'hC0C1C2C3_C4C5C6C7_C8C9CACB_CCCDCECF_D0D1D2D3_D4D5D6D7_D8D9DADB_DCDDDEDF;
    // Line images with different bytes in each 32 B half, so a misplaced
    // or swapped beat shows up at every data width.
    localparam logic [511:0] UT_LINE_A = {UT_PAT_A, UT_PAT_B};
    localparam logic [511:0] UT_LINE_B = {~UT_PAT_B, ~UT_PAT_A};
    localparam logic [63:0]  UT_DATA_1 = 64'h0123_4567_89AB_CDEF;
    localparam logic [63:0]  UT_DATA_2 = 64'hFEDC_BA98_7654_3210;
    localparam logic [63:0]  UT_AMO_OPERAND = 64'h8765_4321_1234_5678;   // distinct bytes

    // Base of the unit-test address range.  Lines inside one test are
    // 0x40 apart, so they fall in different L1.5 sets.
    localparam logic [39:0]  UT_BASE   = 40'h00_0010_0000;

    // Snoop TxnIDs used by the tests (any value distinct per snoop works).
    localparam logic [11:0]  UT_SNP_TXNID = 12'h021;

    // ── Line-state set-up helpers ───────────────────────────────────
    // Install `a` in SC (or UC) with a load miss answered by CompData
    // from the line image `img`.
    task automatic ut_install_clean(input logic [39:0]  a,
                                    input logic [511:0] img,
                                    input bit           unique_state);
        ut_respond(unique_state ? UT_COMPDATA_UC : UT_COMPDATA_SC, img);
        expect_load(a, ut_line_word(img, a));
        expect_req(`CHIE_READCLEAN, a, 1);
        expect_compack(ut_last_req);
    endtask

    // Install `a` in UD: store miss -> ReadUnique -> CompData_UC from the
    // line image `img`, then the store merges and dirties the line.
    task automatic ut_install_ud(input logic [39:0]  a,
                                 input logic [511:0] img,
                                 input logic [63:0]  data);
        ut_respond(UT_COMPDATA_UC, img);
        do_store(a, data);
        expect_req(`CHIE_READUNIQUE, a, 1);
        expect_compack(ut_last_req);
        repeat (50) @(posedge clk);
    endtask

    task automatic ut_snoop(input logic [4:0]  opcode,
                            input logic [39:0] a,
                            input logic        rettosrc = 1'b0);
        ut_info($sformatf("inject snoop opcode=0x%02h addr=0x%010h rettosrc=%0d",
                          opcode, a, rettosrc));
        u_hnf.try_inject_snoop(opcode, UT_SNP_TXNID, {1'b0, a}, rettosrc);
    endtask

    // The last expect_dat message must enable exactly the `nbytes` bytes
    // [off, off+nbytes) of the line, each equal to the matching byte of
    // `data`.  The tests' NC stores and atomics are 4 B (transducer size
    // 3'b011 = MSG_DATA_SIZE_4B).
    function automatic void ut_check_partial_write(input int          off,
                                                   input logic [63:0] data,
                                                   input string       what,
                                                   input int          nbytes = 4);
        int n_bad = 0;
        for (int i = 0; i < 64; i++) begin
            automatic bit want = (i >= off && i < off + nbytes);
            if (ut_last_line_be[i] !== want) begin
                n_bad++;
                if (n_bad <= 4)
                    ut_fail($sformatf("%s: line byte %0d byte-enable=%0b, expected %0b",
                                      what, i, ut_last_line_be[i], want));
            end
            else if (want && ut_last_line[8*i +: 8] !== data[8*(i - off) +: 8]) begin
                n_bad++;
                if (n_bad <= 4)
                    ut_fail($sformatf("%s: line byte %0d = 0x%02h, expected 0x%02h",
                                      what, i, ut_last_line[8*i +: 8], data[8*(i - off) +: 8]));
            end
        end
        if (n_bad == 0)
            ut_pass($sformatf("%s: bytes %0d..%0d enabled and match", what, off, off + nbytes - 1));
    endfunction

    // Atomic result: the old value is the responder's CompData line
    // (UT_LINE_B).  Only the low 32 bits of the word at `a` are
    // compared, so the check holds for 4 B and 8 B atomics alike.
    function automatic void ut_check_amo_ret(input logic [39:0] a);
        logic [63:0] got, exp;
        if (!ut_ret_valid) begin
            ut_fail($sformatf("atomic 0x%010h: no result returned to the CPU port", a));
            return;
        end
        if (ut_ret_type !== `CPX_RESTYPE_ATOMIC_RES)
            ut_fail($sformatf("atomic 0x%010h: return type 0x%h, expected ATOMIC_RES", a, ut_ret_type));
        got = l15_ret_word(ut_ret_data, a, 1'b0);
        exp = ut_line_word(UT_LINE_B, a);
        if (got[31:0] !== exp[31:0])
            ut_fail($sformatf("atomic 0x%010h: expected old value 0x%08h, got 0x%08h", a, exp[31:0], got[31:0]));
        else
            ut_pass($sformatf("atomic 0x%010h returned old value 0x%08h", a, got[31:0]));
    endfunction

    // One AtomicLoad/AtomicSwap transaction on a line that is not cached.
    task automatic ut_atomic(input logic [39:0]                 a,
                             input logic [`L15_AMO_OP_WIDTH-1:0] amo_op,
                             input logic [6:0]                  exp_opcode);
        ut_respond(UT_DBIDRESP_COMPDATA, UT_LINE_B);
        ut_ret_valid = 1'b0;
        do_amo(a, amo_op, UT_AMO_OPERAND);
        repeat (2) @(posedge clk);
        expect_req(exp_opcode, a, 1);
        expect_dat(`CHIE_NONCOPYBACKWRDATA, -1, ut_last_req.txnid, 1'b0);
        // AMOAND x is sent as AtomicLoad_CLR with operand ~x (CLR clears
        // the bits set in the operand), so expect the inverted operand.
        ut_check_partial_write(a[5:0] & 6'h3c,
                               (exp_opcode == `CHIE_ATOMICLOAD_CLR) ? ~UT_AMO_OPERAND : UT_AMO_OPERAND,
                               {ut_req_name(exp_opcode), " operand"});
        expect_compack(ut_last_req);
        ut_check_amo_ret(a);
    endtask

    // ── Tests ───────────────────────────────────────────────────────

    // Load miss -> ReadClean -> CompData_SC -> CompAck; later loads hit.
    task automatic ut_t_readclean();
        logic [39:0] a = UT_BASE + 40'h1000;
        ut_begin("readclean");
        ut_install_clean(a, UT_LINE_A, 1'b0);
        expect_load(a + 40'h08, ut_line_word(UT_LINE_A, a + 40'h08));
        expect_load(a + 40'h30, ut_line_word(UT_LINE_A, a + 40'h30));
        expect_quiet(100, "loads to the SC line hit");
        ut_finish();
    endtask

    // Store miss -> ReadUnique -> CompData_UC -> CompAck; the store merges
    // (line UD), later stores and loads to the line hit.
    task automatic ut_t_readunique();
        logic [39:0] a = UT_BASE + 40'h2000;
        ut_begin("readunique");
        ut_install_ud(a, UT_LINE_A, UT_DATA_1);
        expect_load(a, UT_DATA_1);
        expect_load(a + 40'h08, ut_line_word(UT_LINE_A, a + 40'h08));   // rest of the fill
        do_store(a + 40'h10, UT_DATA_2);                               // UD: silent
        repeat (20) @(posedge clk);
        expect_load(a + 40'h10, UT_DATA_2);
        expect_quiet(100, "stores and loads to the UD line hit");
        ut_finish();
    endtask

`ifdef RNF_TB_HAS_RETRYACK
    localparam bit UT_HAS_RETRYACK = 1'b1;
`else
    localparam bit UT_HAS_RETRYACK = 1'b0;
`endif

    // Store to an SC line, upgrade in the shape the RTL uses: CleanUnique
    // -> Comp_UC, or (RTL without CleanUnique, rnf_ip_features.svh) ReadUnique
    // -> CompData_UC from Home's copy.  Ends with the CompAck.
    task automatic ut_store_upgrade(input logic [39:0] a, input logic [63:0] d);
`ifdef RNF_TB_HAS_CLEANUNIQUE
        ut_respond(UT_COMP_UC);
        do_store(a, d);
        expect_req(`CHIE_CLEANUNIQUE, a, 1);
`else
        ut_respond(UT_COMPDATA_UC);
        do_store(a, d);
        expect_req(`CHIE_READUNIQUE, a, 1);
`endif
        expect_compack(ut_last_req);
    endtask

    // Store to an SC line -> CleanUnique -> Comp_UC -> CompAck.
    task automatic ut_t_cleanunique();
        logic [39:0] a = UT_BASE + 40'h3000;
        ut_begin("cleanunique");
        ut_install_clean(a, UT_LINE_A, 1'b0);
        ut_respond(UT_COMP_UC);
        do_store(a, UT_DATA_1);
        expect_req(`CHIE_CLEANUNIQUE, a, 1);
        expect_compack(ut_last_req);
        repeat (50) @(posedge clk);
        expect_load(a, UT_DATA_1);
        expect_load(a + 40'h08, ut_line_word(UT_LINE_A, a + 40'h08));
        expect_quiet(100, "line is now unique");
        ut_finish();
    endtask

    // Dirty line evicted by same-set loads -> WriteBackFull ->
    // CompDBIDResp -> CopyBackWrData_UD_PD carrying the stored bytes.
    // The same-set loads get default answers; their traffic is not checked.
    task automatic ut_t_writeback();
        logic [39:0] a = UT_BASE + 40'h4000;
        ut_begin("writeback");
        ut_install_ud(a, UT_LINE_A, UT_DATA_1);
        do_set_conflict(a);
        ut_find_req(`CHIE_WRITEBACKFULL, a);
        // Skip the same-set loads' DAT traffic up to this WriteBackFull's data.
        ut_skip_dat_until(ut_last_req.txnid);
        expect_dat(`CHIE_COPYBACKWRDATA, `CHIE_COMP_RESP_UD_PD, ut_last_req.txnid);
        expect_dat_word(a[5:0], UT_DATA_1);
        expect_dat_word(a[5:0] + 8, ut_line_word(UT_LINE_A, a + 40'h08));
        repeat (100) @(posedge clk);
        ut_clear_queues();              // the same-set loads' traffic
        // The line is gone: a reload misses and returns the written-back
        // bytes (the responder's memory absorbed the CopyBackWrData).
        ut_respond(UT_COMPDATA_SC, '0);
        expect_load(a, UT_DATA_1);
        expect_req(`CHIE_READCLEAN, a, 1);
        expect_compack(ut_last_req);
        ut_finish();
    endtask

    // NC load -> ReadNoSnp, data returned, line not allocated.
    task automatic ut_t_readnosnp();
        logic [39:0] a = UT_BASE + 40'h5000;
        ut_begin("readnosnp");
        ut_respond(UT_COMPDATA_UC, UT_LINE_B);
        ut_ret_valid = 1'b0;
        do_load_nc(a);
        repeat (2) @(posedge clk);
        expect_req(`CHIE_READNOSNP, a, 1);
        expect_compack(ut_last_req);
        ut_check_ret(a, ut_line_word(UT_LINE_B, a), "NC load", 1'b1);
        // Not allocated: the second NC load goes to CHI again.
        ut_respond(UT_COMPDATA_UC, UT_LINE_B);
        ut_ret_valid = 1'b0;
        do_load_nc(a + 40'h08);
        repeat (2) @(posedge clk);
        expect_req(`CHIE_READNOSNP, a, 1);
        expect_compack(ut_last_req);
        ut_check_ret(a + 40'h08, ut_line_word(UT_LINE_B, a + 40'h08), "NC load", 1'b1);
        ut_finish();
    endtask

    // NC store -> WriteNoSnpPtl -> DBIDResp -> NonCopyBackWrData -> Comp.
    // MemAttr/Order by address (txreq_encoder): inside CACHED_REGION
    // (rnf_param.v, 'h8000_0000 + 'h8_0000) Normal and unordered
    // (MemAttr 0001, Order 00); anywhere else Device and ordered
    // (MemAttr 0011, Order 11).
    localparam logic [39:0] UT_CACHED_BASE = 40'h00_8000_0000;   // CACHED_REGION_BASE
    localparam logic [39:0] UT_CACHED_SIZE = 40'h00_0008_0000;   // CACHED_REGION_SIZE

    task automatic ut_writenosnp_case(input logic [39:0] a, input logic [63:0] d, input bit device);
        ut_info($sformatf("--- NC store 0x%010h (%s) ---", a, device ? "Device, ordered" : "Normal, unordered"));
        ut_respond(UT_DBIDRESP_COMP);
        do_store_nc(a, d);
        expect_req(`CHIE_WRITENOSNPPTL, a);
        ut_expect_field("WriteNoSnpPtl MemAttr", ut_last_req.memattr, {2'b00, device, 1'b1});
        ut_expect_field("WriteNoSnpPtl Order",   ut_last_req.order,   device ? 2'b11 : 2'b00);
        expect_dat(`CHIE_NONCOPYBACKWRDATA, -1, ut_last_req.txnid, 1'b0);
        ut_check_partial_write(a[5:0], d, "WriteNoSnpPtl data");
        expect_compack(ut_last_req);
        repeat (20) @(posedge clk);
    endtask

    task automatic ut_t_writenosnp();
        ut_begin("writenosnp");
        ut_writenosnp_case(UT_BASE + 40'h6008, UT_DATA_1, 1'b1);                    // below the cached region
        ut_writenosnp_case(UT_CACHED_BASE + 40'h6010, UT_DATA_2, 1'b0);             // inside
        ut_writenosnp_case(UT_CACHED_BASE + UT_CACHED_SIZE - 40'h8, UT_DATA_1, 1'b0); // last word inside
        ut_writenosnp_case(UT_CACHED_BASE + UT_CACHED_SIZE + 40'h18, UT_DATA_2, 1'b1); // just above
        ut_finish();
    endtask

    // Every AtomicLoad variant the encoder emits.
    task automatic ut_t_atomicload();
        ut_begin("atomicload");
        ut_atomic(UT_BASE + 40'h8000, `L15_AMO_OP_ADD,  `CHIE_ATOMICLOAD_ADD);
        ut_atomic(UT_BASE + 40'h8040, `L15_AMO_OP_AND,  `CHIE_ATOMICLOAD_CLR);
        ut_atomic(UT_BASE + 40'h8080, `L15_AMO_OP_OR,   `CHIE_ATOMICLOAD_SET);
        ut_atomic(UT_BASE + 40'h80C0, `L15_AMO_OP_XOR,  `CHIE_ATOMICLOAD_EOR);
        ut_atomic(UT_BASE + 40'h8100, `L15_AMO_OP_MAX,  `CHIE_ATOMICLOAD_SMAX);
        ut_atomic(UT_BASE + 40'h8140, `L15_AMO_OP_MAXU, `CHIE_ATOMICLOAD_UMAX);
        ut_atomic(UT_BASE + 40'h8180, `L15_AMO_OP_MIN,  `CHIE_ATOMICLOAD_SMIN);
        ut_atomic(UT_BASE + 40'h81C0, `L15_AMO_OP_MINU, `CHIE_ATOMICLOAD_UMIN);
        ut_finish();
    endtask

    // Non-invalidating snoop (SnpShared / SnpClean) on a UD line:
    // SnpRespData_SC_PD with the dirty bytes; the line stays readable
    // as SC, so the next store needs CleanUnique.
    task automatic ut_snoop_downgrade(input string name, input logic [4:0] snp_op);
        logic [39:0] a = UT_BASE + 40'h9000;
        ut_begin(name);
        ut_install_ud(a, UT_LINE_A, UT_DATA_1);
        ut_snoop(snp_op, a);
        expect_dat(`CHIE_SNPRESPDATA, `CHIE_SNP_RESP_SC_PD, UT_SNP_TXNID);
        expect_dat_word(a[5:0], UT_DATA_1);
        expect_dat_word(a[5:0] + 8, ut_line_word(UT_LINE_A, a + 40'h08));
        repeat (50) @(posedge clk);
        expect_load(a, UT_DATA_1);
        expect_quiet(100, "load hits the SC line");
        ut_store_upgrade(a, UT_DATA_2);
        repeat (50) @(posedge clk);
        expect_load(a, UT_DATA_2);
        ut_finish();
    endtask

    task automatic ut_t_snpshared(); ut_snoop_downgrade("snpshared", `CHIE_SNPSHARED); endtask
    task automatic ut_t_snpclean();  ut_snoop_downgrade("snpclean",  `CHIE_SNPCLEAN);  endtask

    // Invalidating snoop (SnpUnique / SnpCleanInvalid) on a UD line:
    // SnpRespData_I_PD with the dirty bytes; the next load misses and
    // gets those bytes back from memory.
    task automatic ut_snoop_invalidate(input string name, input logic [4:0] snp_op);
        logic [39:0] a = UT_BASE + 40'hA000;
        ut_begin(name);
        ut_install_ud(a, UT_LINE_A, UT_DATA_1);
        ut_snoop(snp_op, a);
        expect_dat(`CHIE_SNPRESPDATA, `CHIE_SNP_RESP_I_PD, UT_SNP_TXNID);
        expect_dat_word(a[5:0], UT_DATA_1);
        repeat (50) @(posedge clk);
        ut_respond(UT_COMPDATA_SC, '0);
        expect_load(a, UT_DATA_1);
        expect_req(`CHIE_READCLEAN, a, 1);
        expect_compack(ut_last_req);
        ut_finish();
    endtask

    task automatic ut_t_snpunique();       ut_snoop_invalidate("snpunique",       `CHIE_SNPUNIQUE);       endtask
    task automatic ut_t_snpcleaninvalid(); ut_snoop_invalidate("snpcleaninvalid", `CHIE_SNPCLEANINVALID); endtask

    // SnpMakeInvalid on a UD line: dataless SnpResp_I, dirty data is
    // discarded, so the next load returns the original fill.
    task automatic ut_t_snpmakeinvalid();
        logic [39:0] a = UT_BASE + 40'hB000;
        ut_begin("snpmakeinvalid");
        ut_install_ud(a, UT_LINE_A, UT_DATA_1);
        ut_snoop(`CHIE_SNPMAKEINVALID, a);
        expect_rsp(`CHIE_SNPRESP, `CHIE_SNP_RESP_I, UT_SNP_TXNID);
        repeat (50) @(posedge clk);
        ut_respond(UT_COMPDATA_SC, '0);
        expect_load(a, ut_line_word(UT_LINE_A, a));
        expect_req(`CHIE_READCLEAN, a, 1);
        expect_compack(ut_last_req);
        ut_finish();
    endtask

    // SnpUnique to a line the RN-F never had: dataless SnpResp_I.
    task automatic ut_t_snpunique_empty();
        logic [39:0] a = UT_BASE + 40'hC000;
        ut_begin("snpunique_empty");
        ut_snoop(`CHIE_SNPUNIQUE, a);
        expect_rsp(`CHIE_SNPRESP, `CHIE_SNP_RESP_I, UT_SNP_TXNID);
        ut_finish();
    endtask

    // SnpShared with RetToSrc=1 on a clean SC line: SnpRespData_SC with
    // the clean bytes; the line stays SC.
    task automatic ut_t_rettosrc_snp();
        logic [39:0] a = UT_BASE + 40'hD000;
        ut_begin("rettosrc_snp");
        ut_install_clean(a, UT_LINE_B, 1'b0);
        ut_snoop(`CHIE_SNPSHARED, a, 1'b1);
        expect_dat(`CHIE_SNPRESPDATA, `CHIE_SNP_RESP_SC, UT_SNP_TXNID);
        expect_dat_word(a[5:0], ut_line_word(UT_LINE_B, a));
        repeat (50) @(posedge clk);
        expect_load(a, ut_line_word(UT_LINE_B, a));
        expect_quiet(100, "load hits the SC line");
        ut_finish();
    endtask

    // Store miss answered with RetryAck + PCrdGrant: the RN-F must resend
    // ReadUnique with AllowRetry=0 and the granted PCrdType (0).
    task automatic ut_t_readunique_retry();
        logic [39:0] a = UT_BASE + 40'hE000;
        ut_begin("readunique_retry");
        ut_respond(UT_RETRYACK);
        ut_respond(UT_COMPDATA_UC, UT_LINE_A);
        do_store(a, UT_DATA_1);
        expect_req(`CHIE_READUNIQUE, a, 1);
        expect_req(`CHIE_READUNIQUE, a, 0, 0);
        expect_compack(ut_last_req);
        repeat (50) @(posedge clk);
        expect_load(a, UT_DATA_1);
        expect_quiet(100, "line is UD after the retry");
        ut_finish();
    endtask

    // Store to an SC line answered with RetryAck + PCrdGrant.  Unlike the
    // other requests, a (non-exclusive) CleanUnique is NOT resent: the
    // line may have been invalidated by a snoop meanwhile, so the RN-F
    // returns the granted credit (PCrdReturn, PCrdType 0) and the L1.5
    // reissues the store as a fresh line fill -- ReadUnique with
    // AllowRetry=1, answered with full data (rx_control.sv RETRY_REQ /
    // RETURN_PCREDIT, rnf_pipeline.v L15_NOC1_GEN_RETRY_REQ).
    task automatic ut_t_cleanunique_retry();
        logic [39:0] a = UT_BASE + 40'hF000;
        ut_begin("cleanunique_retry");
        ut_install_clean(a, UT_LINE_A, 1'b0);
        ut_respond(UT_RETRYACK);                 // CleanUnique
        ut_respond(UT_COMPDATA_UC, UT_LINE_A);    // ReadUnique
        do_store(a, UT_DATA_1);
        expect_req(`CHIE_CLEANUNIQUE, a, 1);
        expect_pcrdreturn(0);
        expect_req(`CHIE_READUNIQUE, a, 1, 0);
        expect_compack(ut_last_req);
        repeat (50) @(posedge clk);
        expect_load(a, UT_DATA_1);
        expect_quiet(100, "line is UD after the retry");
        ut_finish();
    endtask

    // Forwarding snoops: the requester the RN-F must send its data to.
    localparam logic [CHIE_NID_WIDTH_PARAM-1:0] UT_FWD_NID   = 7'd3;
    localparam logic [11:0]                     UT_FWD_TXNID = 12'h0AB;

    // DataID of DAT beat `b` of a full line: the beat holds the line's
    // bytes from b*UT_BEAT_BYTES on, and DataID counts 16 B chunks.
    function automatic logic [1:0] ut_beat_dataid(input int b);
        return 2'(b * UT_BEAT_BYTES / 16);
    endfunction

    // The 8 B word at `addr` of the 64 B line image `l`.
    function automatic logic [63:0] ut_line_word(input logic [511:0] l, input logic [39:0] addr);
        return l[8*(addr[5:0] & 6'h38) +: 64];
    endfunction

    // `l` with the 8 B word at `addr` replaced by `w`.
    function automatic logic [511:0] ut_line_put(input logic [511:0] l, input logic [39:0] addr,
                                                 input logic [63:0] w);
        l[8*(addr[5:0] & 6'h38) +: 64] = w;
        return l;
    endfunction

    // Install `a` in SC (or UC) from the full line image `img`, which the
    // responder memory is preloaded with.
    task automatic ut_install_line(input logic [39:0] a, input logic [511:0] img,
                                   input bit unique_state);
        u_hnf.preload_line(a, img);
        ut_respond(unique_state ? UT_COMPDATA_UC : UT_COMPDATA_SC);
        expect_load(a, ut_line_word(img, a));
        expect_req(`CHIE_READCLEAN, a, 1);
        expect_compack(ut_last_req);
    endtask

    task automatic ut_snoop_fwd(input logic [4:0]  opcode,
                                input logic [39:0] a,
                                input logic [11:0] snp_txnid = UT_SNP_TXNID,
                                input logic [11:0] fwd_txnid = UT_FWD_TXNID);
        ut_info($sformatf("inject snoop opcode=0x%02h addr=0x%010h fwdnid=%0d fwdtxnid=0x%03h",
                          opcode, a, UT_FWD_NID, fwd_txnid));
        u_hnf.try_inject_snoop(opcode, snp_txnid, {1'b0, a}, 1'b0, UT_FWD_NID, fwd_txnid);
    endtask

    // Identifier fields of data forwarded to the requester (CHI-E 2.6.3):
    // TgtID = FwdNID, TxnID = FwdTxnID, HomeNID = the snoop's SrcID,
    // DBID = the snoop's TxnID.
    function automatic void ut_check_fwd_ids(input logic [11:0] snp_txnid,
                                             input logic [11:0] fwd_txnid = UT_FWD_TXNID);
        ut_expect_field("forwarded CompData TgtID (= FwdNID)",    ut_last_dat.tgtid,   UT_FWD_NID);
        ut_expect_field("forwarded CompData TxnID (= FwdTxnID)",  ut_last_dat.txnid,   fwd_txnid);
        ut_expect_field("forwarded CompData HomeNID (= snoop SrcID)",
                        ut_last_dat.homenid, u_hnf.HNF_NID_PARAM);
        ut_expect_field("forwarded CompData DBID (= snoop TxnID)", ut_last_dat.dbid,   snp_txnid);
    endfunction

    // ── separate_response ───────────────────────────────────────────
    // RespSepData + DataSepResp instead of CompData, in both orders, for
    // a load miss (ReadClean -> SC) and a store miss (ReadUnique -> UC).
    // The responder holds 60 cycles between the two parts.  The
    // always-on rule rejects a CompAck sent on DataSepResp alone; here we
    // also check the data, the state installed, and that CompAck comes.
    // The data for `txnid` came as DataSepResp beats (not CompData).
    function automatic void ut_check_rx_datasep(input logic [11:0] txnid);
        int n = 0, bad = 0;
        foreach (ut_rx_dat_q[i])
            if (ut_rx_dat_q[i].txnid == txnid) begin
                n++;
                if (ut_rx_dat_q[i].opcode != `CHIE_DATASEPRESP) bad++;
            end
        if (n != UT_BEATS || bad != 0)
            ut_fail($sformatf("responder sent %0d data beat(s), %0d not DataSepResp", n, bad));
        else
            ut_pass($sformatf("data came as %0d DataSepResp beats", n));
    endfunction

    task automatic ut_sep_case(input logic [39:0] a, input bit store, input logic [1:0] sep);
        string order = (sep == UT_SEP_RSP_FIRST) ? "RespSepData first" : "DataSepResp first";
        u_hnf.preload_line(a, UT_LINE_A);
        ut_info($sformatf("--- %s miss, %s ---", store ? "store" : "load", order));
        ut_rx_dat_q.delete();
        if (store) begin
            ut_respond(UT_COMPDATA_UC, '0, 2'b00, 1'b0, sep);
            do_store(a, UT_DATA_1);
            expect_req(`CHIE_READUNIQUE, a, 1);
            expect_compack(ut_last_req);
            ut_check_rx_datasep(ut_last_req.txnid);
            repeat (50) @(posedge clk);
            expect_load(a, UT_DATA_1);
            expect_load(a + 40'h30, ut_line_word(UT_LINE_A, a + 40'h30));
            expect_quiet(100, {"line is UD (", order, ")"});
        end
        else begin
            ut_respond(UT_COMPDATA_SC, '0, 2'b00, 1'b0, sep);
            expect_load(a, ut_line_word(UT_LINE_A, a));
            expect_req(`CHIE_READCLEAN, a, 1);
            expect_compack(ut_last_req);
            ut_check_rx_datasep(ut_last_req.txnid);
            expect_load(a + 40'h30, ut_line_word(UT_LINE_A, a + 40'h30));
            expect_quiet(100, {"line is SC (", order, ")"});
            // SC, not UC: the next store needs an upgrade.
            ut_store_upgrade(a, UT_DATA_2);
        end
    endtask

    task automatic ut_t_separate_response();
        ut_begin("separate_response");
        u_hnf.set_response_delay(60);
        ut_sep_case(UT_BASE + 40'h1_0000, 1'b0, UT_SEP_RSP_FIRST);
        ut_sep_case(UT_BASE + 40'h1_0040, 1'b0, UT_SEP_DAT_FIRST);
        ut_sep_case(UT_BASE + 40'h1_0080, 1'b1, UT_SEP_RSP_FIRST);
        ut_sep_case(UT_BASE + 40'h1_00C0, 1'b1, UT_SEP_DAT_FIRST);
        u_hnf.set_response_delay(0);
        ut_finish();
    endtask

    // ── snpuniquefwd ────────────────────────────────────────────────
    // CHI-E Table 4-54.  UD: CompData_UD_PD to the requester (dirty passed
    // to it, not to Home) + SnpResp_I_Fwded_UD_PD.  SC: CompData_UC +
    // SnpResp_I_Fwded_UC.  The line ends Invalid and memory is not
    // updated, so a reload returns the pre-store image.
    task automatic ut_t_snpuniquefwd();
        logic [39:0] a = UT_BASE + 40'h1_1000;
        logic [39:0] b = UT_BASE + 40'h1_1040;
        ut_begin("snpuniquefwd");
        // UD line
        u_hnf.preload_line(a, UT_LINE_A);
        ut_install_ud(a, '0, UT_DATA_1);
        ut_snoop_fwd(`CHIE_SNPUNIQUEFWD, a);
        expect_dat(`CHIE_COMPDATA, `CHIE_COMP_RESP_UD_PD, UT_FWD_TXNID);
        ut_expect_line("forwarded CompData_UD_PD", ut_line_put(UT_LINE_A, a, UT_DATA_1));
        ut_check_fwd_ids(UT_SNP_TXNID);
        expect_rsp(`CHIE_SNPRESPFWDED, `CHIE_SNP_RESP_I, UT_SNP_TXNID);
        ut_expect_field("SnpRespFwded FwdState (UD_PD)", ut_last_rsp.fwdstate, `CHIE_COMP_RESP_UD_PD);
        ut_expect_field("SnpRespFwded TgtID (Home)",     ut_last_rsp.tgtid,    u_hnf.HNF_NID_PARAM);
        repeat (50) @(posedge clk);
        ut_respond(UT_COMPDATA_SC);
        expect_load(a, ut_line_word(UT_LINE_A, a));
        expect_req(`CHIE_READCLEAN, a, 1);
        expect_compack(ut_last_req);
        // SC line
        ut_install_line(b, UT_LINE_B, 1'b0);
        ut_snoop_fwd(`CHIE_SNPUNIQUEFWD, b);
        expect_dat(`CHIE_COMPDATA, `CHIE_COMP_RESP_UC, UT_FWD_TXNID);
        ut_expect_line("forwarded CompData_UC", UT_LINE_B);
        ut_check_fwd_ids(UT_SNP_TXNID);
        expect_rsp(`CHIE_SNPRESPFWDED, `CHIE_SNP_RESP_I, UT_SNP_TXNID);
        ut_expect_field("SnpRespFwded FwdState (UC)", ut_last_rsp.fwdstate, `CHIE_COMP_RESP_UC);
        repeat (50) @(posedge clk);
        ut_respond(UT_COMPDATA_SC);
        expect_load(b, ut_line_word(UT_LINE_B, b));
        expect_req(`CHIE_READCLEAN, b, 1);
        expect_compack(ut_last_req);
        ut_finish();
    endtask

    // ── snpcleanfwd ─────────────────────────────────────────────────
    // CHI-E Table 4-52.  UD: CompData_SC to the requester and
    // SnpRespData_SC_PD_Fwded_SC to Home (the dirty line goes to Home);
    // the line stays SC.  UC: CompData_SC + SnpResp_SC_Fwded_SC.
    task automatic ut_t_snpcleanfwd();
        logic [39:0]  a = UT_BASE + 40'h1_2000;
        logic [39:0]  b = UT_BASE + 40'h1_2040;
        logic [511:0] la;
        ut_begin("snpcleanfwd");
        // UD line
        u_hnf.preload_line(a, UT_LINE_A);
        ut_install_ud(a, '0, UT_DATA_1);
        la = ut_line_put(UT_LINE_A, a, UT_DATA_1);
        ut_snoop_fwd(`CHIE_SNPCLEANFWD, a);
        expect_dat(`CHIE_COMPDATA, `CHIE_COMP_RESP_SC, UT_FWD_TXNID);
        ut_expect_line("forwarded CompData_SC", la);
        ut_check_fwd_ids(UT_SNP_TXNID);
        expect_dat(`CHIE_SNPRESPDATAFWDED, `CHIE_SNP_RESP_SC_PD, UT_SNP_TXNID);
        ut_expect_line("SnpRespDataFwded_SC_PD", la);
        ut_expect_field("SnpRespDataFwded FwdState (SC)", ut_last_dat.fwdstate, `CHIE_COMP_RESP_SC);
        ut_expect_field("SnpRespDataFwded TgtID (Home)",  ut_last_dat.tgtid,    u_hnf.HNF_NID_PARAM);
        repeat (50) @(posedge clk);
        expect_load(a, UT_DATA_1);
        expect_quiet(100, "load hits the SC line");
        ut_respond(UT_COMP_UC);
        do_store(a, UT_DATA_2);
        expect_req(`CHIE_CLEANUNIQUE, a, 1);
        expect_compack(ut_last_req);
        repeat (50) @(posedge clk);
        expect_load(a, UT_DATA_2);
        // UC line
        ut_install_line(b, UT_LINE_B, 1'b1);
        ut_snoop_fwd(`CHIE_SNPCLEANFWD, b);
        expect_dat(`CHIE_COMPDATA, `CHIE_COMP_RESP_SC, UT_FWD_TXNID);
        ut_expect_line("forwarded CompData_SC", UT_LINE_B);
        ut_check_fwd_ids(UT_SNP_TXNID);
        expect_rsp(`CHIE_SNPRESPFWDED, `CHIE_SNP_RESP_SC, UT_SNP_TXNID);
        ut_expect_field("SnpRespFwded FwdState (SC)", ut_last_rsp.fwdstate, `CHIE_COMP_RESP_SC);
        repeat (50) @(posedge clk);
        expect_load(b, ut_line_word(UT_LINE_B, b));
        expect_quiet(100, "load hits the SC line");
        ut_finish();
    endtask

    // ── snppreferunique ─────────────────────────────────────────────
    // Outside an exclusive sequence SnpPreferUnique behaves as SnpUnique
    // (CHI-E Table 4-43): UD -> SnpRespData_I_PD.  Inside one -- LR done
    // (exclusive ReadClean answered EXOK), SC not yet -- the snoopee must
    // keep the line (Table 4-42): SC -> SnpResp_SC, and the following SC
    // succeeds with an exclusive CleanUnique.  This is the case the VHDL
    // TB has disabled (commit 4b73b9b).
    task automatic ut_t_snppreferunique();
        logic [39:0] a = UT_BASE + 40'h1_3000;
        logic [39:0] b = UT_BASE + 40'h1_3040;
        ut_begin("snppreferunique");
        // No exclusive sequence: invalidating.
        u_hnf.preload_line(a, UT_LINE_A);
        ut_install_ud(a, '0, UT_DATA_1);
        ut_snoop(`CHIE_SNPPREFERUNIQUE, a);
        expect_dat(`CHIE_SNPRESPDATA, `CHIE_SNP_RESP_I_PD, UT_SNP_TXNID);
        ut_expect_line("SnpRespData_I_PD", ut_line_put(UT_LINE_A, a, UT_DATA_1));
        repeat (50) @(posedge clk);
        ut_respond(UT_COMPDATA_SC);
        expect_load(a, UT_DATA_1);              // gone from the RN-F, back from memory
        expect_req(`CHIE_READCLEAN, a, 1);
        expect_compack(ut_last_req);
        // Exclusive sequence: LR -> SnpPreferUnique -> SC.
        u_hnf.preload_line(b, UT_LINE_B);
        ut_respond(UT_COMPDATA_SC, '0, UT_EXOK);
        ut_ret_valid = 1'b0;
        do_amo(b, `L15_AMO_OP_LR, 64'h0);
        repeat (2) @(posedge clk);
        expect_req(`CHIE_READCLEAN, b, 1);
        if (ut_last_req.excl !== 1'b1) ut_fail("LR: ReadClean without Excl=1");
        else                           ut_pass("LR: ReadClean has Excl=1");
        expect_compack(ut_last_req);
        ut_check_ret(b, ut_line_word(UT_LINE_B, b), "LR");
        ut_snoop(`CHIE_SNPPREFERUNIQUE, b);
        expect_rsp(`CHIE_SNPRESP, `CHIE_SNP_RESP_SC, UT_SNP_TXNID);
        repeat (50) @(posedge clk);
        ut_respond(UT_COMP_UC, '0, UT_EXOK);
        ut_ret_valid = 1'b0;
        do_amo(b, `L15_AMO_OP_SC, UT_DATA_1);
        repeat (2) @(posedge clk);
        expect_req(`CHIE_CLEANUNIQUE, b, 1);
        if (ut_last_req.excl !== 1'b1) ut_fail("SC: CleanUnique without Excl=1");
        else                           ut_pass("SC: CleanUnique has Excl=1");
        expect_compack(ut_last_req);
        repeat (50) @(posedge clk);
        // The SC stored its 4 bytes: the line kept the reservation.
        expect_load(b, {ut_line_word(UT_LINE_B, b)[63:32], UT_DATA_1[31:0]});
        expect_quiet(100, "line is UD after the SC");
        ut_finish();
    endtask

    // ── reversedataresponse ─────────────────────────────────────────
    // CompData beats in reverse DataID order (on a 256-bit bus: 2, then 0)
    // for a load miss and a store miss; every word of the line must land
    // in place.  Not applicable when a line is a single beat.
    task automatic ut_t_reversedataresponse();
        logic [39:0] a = UT_BASE + 40'h1_4000;
        logic [39:0] b = UT_BASE + 40'h1_4040;
        string       exp_ids = "";
        bit          order_ok;
        ut_begin("reversedataresponse");
        if (UT_BEATS == 1)
            ut_skip($sformatf("a line is one DAT beat at CHIE_DATA_WIDTH_PARAM=%0d", CHIE_DATA_WIDTH_PARAM));
        for (int k = 0; k < UT_BEATS; k++)
            exp_ids = {exp_ids, (k == 0) ? "" : ", ", $sformatf("%0d", ut_beat_dataid(UT_BEATS - 1 - k))};
        u_hnf.preload_line(a, UT_LINE_A);
        u_hnf.preload_line(b, UT_LINE_B);
        ut_rx_dat_q.delete();
        ut_respond(UT_COMPDATA_SC, '0, 2'b00, 1'b1);
        expect_load(a, ut_line_word(UT_LINE_A, a));
        expect_req(`CHIE_READCLEAN, a, 1);
        expect_compack(ut_last_req);
        order_ok = (ut_rx_dat_q.size() == UT_BEATS);
        for (int k = 0; order_ok && k < UT_BEATS; k++)
            if (ut_rx_dat_q[k].dataid != ut_beat_dataid(UT_BEATS - 1 - k)) order_ok = 1'b0;
        if (!order_ok)
            ut_fail($sformatf("responder did not send DataID %s (%0d beats)", exp_ids, ut_rx_dat_q.size()));
        else
            ut_pass($sformatf("CompData sent as DataID %s", exp_ids));
        for (int o = 8; o < 64; o += 8)
            expect_load(a + o, ut_line_word(UT_LINE_A, a + o));
        expect_quiet(100, "loads hit the SC line");
        ut_respond(UT_COMPDATA_UC, '0, 2'b00, 1'b1);
        do_store(b + 40'h28, UT_DATA_1);
        expect_req(`CHIE_READUNIQUE, b, 1);
        expect_compack(ut_last_req);
        repeat (50) @(posedge clk);
        for (int o = 0; o < 64; o += 8)
            expect_load(b + o, (o == 'h28) ? UT_DATA_1 : ut_line_word(UT_LINE_B, b + o));
        expect_quiet(100, "loads hit the UD line");
        ut_finish();
    endtask

    // ── mixeddataresponse ───────────────────────────────────────────
    // Two outstanding requests -- a store miss (ReadUnique to `a`) and a
    // load miss (ReadClean to `b`) -- answered with their CompData beats
    // interleaved: a's beats in order, b's in reverse, alternating (on a
    // 256-bit bus a.0, b.2, a.2, b.0; with one beat per line, a then b).
    // Each line must assemble from its own beats only.
    task automatic ut_send_beat(input ut_req_t r, input logic [2:0] resp,
                                input logic [511:0] img, input logic [1:0] dataid);
        automatic int off = 16 * dataid;         // line byte offset of the beat
        ut_info($sformatf("send CompData txnid=0x%03h resp=%03b DataID=%0d", r.txnid, resp, dataid));
        u_hnf.send_dat_flit(u_hnf.build_compdata(r.txnid, resp, 1'b0,
                                                 img[8*off +: CHIE_DATA_WIDTH_PARAM], dataid,
                                                 `CHIE_COMPDATA, 2'b00, r.addr[5:4]));
    endtask

    task automatic ut_t_mixeddataresponse();
        logic [39:0] a = UT_BASE + 40'h1_5000;
        logic [39:0] b = UT_BASE + 40'h1_5040;
        ut_req_t     ra, rb;
        ut_begin("mixeddataresponse");
        ut_respond(UT_HOLD);                     // ReadUnique a
        ut_respond(UT_HOLD);                     // ReadClean b
        do_store(a, UT_DATA_1);
        expect_req(`CHIE_READUNIQUE, a, 1);
        ra = ut_last_req;
        ut_ret_valid = 1'b0;
        fork
            do_load(b);
        join_none
        expect_req(`CHIE_READCLEAN, b, 1);
        rb = ut_last_req;
        repeat (10) @(posedge clk);
        for (int k = 0; k < UT_BEATS; k++) begin
            ut_send_beat(ra, `CHIE_COMP_RESP_UC, UT_LINE_A, ut_beat_dataid(k));
            ut_send_beat(rb, `CHIE_COMP_RESP_SC, UT_LINE_B, ut_beat_dataid(UT_BEATS - 1 - k));
        end
        wait fork;
        // do_load returns on the first CPU-port message, which can come
        // before the load data: wait for the data itself.
        ut_wait_ret("load");
        ut_check_ret(b, ut_line_word(UT_LINE_B, b), "load");
        ut_find_rsp(`CHIE_COMPACK, ra.txnid);
        ut_find_rsp(`CHIE_COMPACK, rb.txnid);
        repeat (50) @(posedge clk);
        for (int o = 0; o < 64; o += 8) begin
            expect_load(a + o, (o == 0) ? UT_DATA_1 : ut_line_word(UT_LINE_A, a + o));
            expect_load(b + o, ut_line_word(UT_LINE_B, b + o));
        end
        expect_quiet(100, "both lines installed");
        ut_finish();
    endtask

    // ── coherencystress ─────────────────────────────────────────────
    // Random loads, stores and snoops on a few lines (all in different
    // sets), checked against a model of the RN-F's line state and of
    // memory.  HN-F answers are randomised too: UC/SC/UD_PD data, beat
    // order, separate response, RetryAck, response delay.  Snoop
    // responses -- all 18 snoop types -- are accepted if CHI-E Tables
    // 4-41 .. 4-56 permit them (ut_snp_legal; SD excluded: the L1.5 is
    // MESI), and the model follows the state the response reports.
    // Stops at the first failed check.
    //   +UT_SEED=<n> (default 1)   +UT_ITERS=<n> (default 200)
    typedef enum { UT_ST_I, UT_ST_SC, UT_ST_UC, UT_ST_UD } ut_lstate_e;
    localparam int UT_NLINES = 6;            // lines used by coherencystress
    localparam int UT_SMAX   = 96;           // model slots (snoop_types uses one per case)
    logic [39:0]  ut_s_line  [UT_SMAX];
    ut_lstate_e   ut_s_st    [UT_SMAX];
    logic [511:0] ut_s_cache [UT_SMAX];     // RN-F copy (valid unless I)
    logic [511:0] ut_s_mem   [UT_SMAX];     // HN-F memory

    function automatic string ut_st_name(input ut_lstate_e s);
        case (s) UT_ST_I: return "I"; UT_ST_SC: return "SC"; UT_ST_UC: return "UC"; default: return "UD"; endcase
    endfunction

    // A miss: random CompData shape, optional RetryAck first.
    task automatic ut_s_fill(input bit store, input int k, output ut_lstate_e st, output bit retry);
        automatic bit     uniq  = $urandom_range(1);
        automatic bit     rev   = $urandom_range(1);
        automatic int     sep   = $urandom_range(2);
        ut_resp_kind_e    kind;
        retry = ($urandom_range(4) == 0);
`ifndef RNF_TB_HAS_RETRYACK
        retry = 1'b0;
`endif
        if (store) kind = uniq ? UT_COMPDATA_UD_PD : UT_COMPDATA_UC;
        else       kind = uniq ? UT_COMPDATA_UC    : UT_COMPDATA_SC;
        st = store ? UT_ST_UD : (uniq ? UT_ST_UC : UT_ST_SC);
        ut_info($sformatf("    fill: %s%s rev=%0d sep=%0d", retry ? "RetryAck, then " : "",
                          kind.name(), rev, sep));
        if (retry) ut_respond(UT_RETRYACK);
        ut_respond(kind, '0, 2'b00, rev, 2'(sep));
    endtask

    task automatic ut_s_load(input int k, input logic [39:0] a);
        if (ut_s_st[k] == UT_ST_I) begin
            ut_lstate_e st;
            bit         retry;
            ut_s_fill(1'b0, k, st, retry);
            expect_load(a, ut_line_word(ut_s_mem[k], a));
            expect_req(`CHIE_READCLEAN, a, 1);
            if (retry) expect_req(`CHIE_READCLEAN, a, 0, 0);
            expect_compack(ut_last_req);
            ut_s_cache[k] = ut_s_mem[k];
            ut_s_st[k]    = st;
        end
        else
            expect_load(a, ut_line_word(ut_s_cache[k], a));
    endtask

    task automatic ut_s_store(input int k, input logic [39:0] a);
        logic [63:0] w = {$urandom, $urandom};
        case (ut_s_st[k])
            UT_ST_I: begin
                ut_lstate_e st;
                bit         retry;
                ut_s_fill(1'b1, k, st, retry);
                do_store(a, w);
                expect_req(`CHIE_READUNIQUE, a, 1);
                if (retry) expect_req(`CHIE_READUNIQUE, a, 0, 0);
                expect_compack(ut_last_req);
                ut_s_cache[k] = ut_line_put(ut_s_mem[k], a, w);
            end
            UT_ST_SC: begin
`ifndef RNF_TB_HAS_CLEANUNIQUE
                // No CleanUnique in this RTL: the upgrade is a ReadUnique,
                // answered from Home's copy (= the clean SC copy).
                ut_respond(UT_COMPDATA_UC, '0, 2'b00, $urandom_range(1), 2'($urandom_range(2)));
                do_store(a, w);
                expect_req(`CHIE_READUNIQUE, a, 1);
`else
                if (UT_HAS_RETRYACK && $urandom_range(4) == 0) begin
                    // CleanUnique retried: PCrdReturn, then a fresh ReadUnique.
                    ut_info("    CleanUnique: RetryAck");
                    ut_respond(UT_RETRYACK);
                    ut_respond(UT_COMPDATA_UC, '0, 2'b00, $urandom_range(1), 2'($urandom_range(2)));
                    do_store(a, w);
                    expect_req(`CHIE_CLEANUNIQUE, a, 1);
                    expect_pcrdreturn(0);
                    expect_req(`CHIE_READUNIQUE, a, 1, 0);
                end
                else begin
                    ut_respond(UT_COMP_UC);
                    do_store(a, w);
                    expect_req(`CHIE_CLEANUNIQUE, a, 1);
                end
`endif
                expect_compack(ut_last_req);
                ut_s_cache[k] = ut_line_put(ut_s_cache[k], a, w);
            end
            default: begin                                   // UC / UD: silent
                do_store(a, w);
                ut_s_cache[k] = ut_line_put(ut_s_cache[k], a, w);
            end
        endcase
        ut_s_st[k] = UT_ST_UD;
        repeat (20) @(posedge clk);
    endtask

    // ── Snoop model ───────────
    // ut_s_snoop_op() injects one snoop on model line k and accepts the
    // response if CHI-E Tables 4-41 .. 4-56 permit it for the line's
    // state, then moves the model to the final state the response
    // reports.  Checked: forwarded data (opcode, Resp, ids, line image),
    // the response to Home (opcode, Resp, FwdState, data), PassDirty,
    // RetToSrc and data-required rules.  SD is rejected: the L1.5 is MESI.
    function automatic bit ut_snp_is_fwd(input logic [4:0] op);
        return op == `CHIE_SNPSHAREDFWD || op == `CHIE_SNPCLEANFWD || op == `CHIE_SNPONCEFWD ||
               op == `CHIE_SNPNOTSHAREDDIRTYFWD || op == `CHIE_SNPPREFERUNIQUEFWD ||
               op == `CHIE_SNPUNIQUEFWD;
    endfunction

    // Snoops whose RetToSrc may be 1 (and that must then return data from SC).
    function automatic bit ut_snp_has_rts(input logic [4:0] op);
        return op == `CHIE_SNPSHARED || op == `CHIE_SNPCLEAN || op == `CHIE_SNPONCE ||
               op == `CHIE_SNPNOTSHAREDDIRTY || op == `CHIE_SNPUNIQUE || op == `CHIE_SNPPREFERUNIQUE;
    endfunction

    function automatic string ut_snp_name(input logic [4:0] op);
        case (op)
            `CHIE_SNPSHARED:            return "SnpShared";
            `CHIE_SNPCLEAN:             return "SnpClean";
            `CHIE_SNPONCE:              return "SnpOnce";
            `CHIE_SNPNOTSHAREDDIRTY:    return "SnpNotSharedDirty";
            `CHIE_SNPUNIQUESTASH:       return "SnpUniqueStash";
            `CHIE_SNPMAKEINVALIDSTASH:  return "SnpMakeInvalidStash";
            `CHIE_SNPUNIQUE:            return "SnpUnique";
            `CHIE_SNPCLEANSHARED:       return "SnpCleanShared";
            `CHIE_SNPCLEANINVALID:      return "SnpCleanInvalid";
            `CHIE_SNPMAKEINVALID:       return "SnpMakeInvalid";
            `CHIE_SNPQUERY:             return "SnpQuery";
            `CHIE_SNPSHAREDFWD:         return "SnpSharedFwd";
            `CHIE_SNPCLEANFWD:          return "SnpCleanFwd";
            `CHIE_SNPONCEFWD:           return "SnpOnceFwd";
            `CHIE_SNPNOTSHAREDDIRTYFWD: return "SnpNotSharedDirtyFwd";
            `CHIE_SNPPREFERUNIQUE:      return "SnpPreferUnique";
            `CHIE_SNPPREFERUNIQUEFWD:   return "SnpPreferUniqueFwd";
            `CHIE_SNPUNIQUEFWD:         return "SnpUniqueFwd";
            default:                    return $sformatf("Snp_0x%02h", op);
        endcase
    endfunction

    // Is this response legal?  fwd_resp / fwdstate only matter when
    // got_fwd.  No exclusive sequence is open on model lines, but the
    // SnpPreferUnique(Fwd) non-invalidating tables are protocol compliant
    // at any time (CHI-E 4.8.3), so both are accepted.
    function automatic bit ut_snp_legal(input  logic [4:0] op,
                                        input  ut_lstate_e s0,
                                        input  bit         rts,
                                        input  bit         got_fwd,
                                        input  logic [2:0] fwd_resp,
                                        input  bit         got_dat,
                                        input  logic [2:0] resp,
                                        input  logic [2:0] fwdstate,
                                        output ut_lstate_e fin,
                                        output string      why);
        automatic logic [1:0] code  = resp[1:0];
        automatic bit         pd    = resp[2];
        automatic bit         clean = (s0 == UT_ST_SC || s0 == UT_ST_UC);
        automatic bit         fwdop = ut_snp_is_fwd(op);
        fin = UT_ST_I;
        why = "";
        case (code)
            2'b00: fin = UT_ST_I;
            2'b01: fin = UT_ST_SC;
            2'b10: fin = pd ? UT_ST_UC : s0;             // UC_PD from UD; else keeps UC / UD
            2'b11: begin why = "SD state (not reachable in the MESI L1.5)"; return 0; end
        endcase
        if (s0 == UT_ST_I) begin
            if (got_fwd || got_dat || resp != `CHIE_SNP_RESP_I) begin
                why = "line is I: only SnpResp_I, no data, no forwarding"; return 0;
            end
            return 1;
        end
        if (code == 2'b10 && s0 == UT_ST_SC) begin why = "unique state reported for an SC line"; return 0; end
        if (pd && (!got_dat || s0 != UT_ST_UD)) begin
            why = got_dat ? "PassDirty from a clean line" : "PassDirty on a dataless response"; return 0;
        end
        // Final states the snoop permits.
        case (op)
            `CHIE_SNPUNIQUE, `CHIE_SNPCLEANINVALID, `CHIE_SNPMAKEINVALID,
            `CHIE_SNPUNIQUESTASH, `CHIE_SNPMAKEINVALIDSTASH, `CHIE_SNPUNIQUEFWD:
                if (fin != UT_ST_I) begin why = "invalidating snoop: must end I"; return 0; end
            `CHIE_SNPCLEANSHARED:
                if (fin == UT_ST_UD) begin why = "SnpCleanShared: the line must end clean"; return 0; end
            `CHIE_SNPONCE, `CHIE_SNPONCEFWD: ;               // may keep the line
            `CHIE_SNPQUERY:
                if (fin != s0 || got_dat) begin why = "SnpQuery: report the state, change nothing, no data"; return 0; end
            default:                                          // Shared/Clean/NSD/PreferUnique (+Fwd)
                if (fin != UT_ST_I && fin != UT_ST_SC) begin why = "must end SC or I"; return 0; end
        endcase
        // Data to Home.
        if (s0 == UT_ST_UD) begin
            automatic bit dirty_fwd = got_fwd && fwd_resp[2];   // CompData_UD_PD / SD_PD
            if (op == `CHIE_SNPMAKEINVALID || op == `CHIE_SNPMAKEINVALIDSTASH || op == `CHIE_SNPQUERY) begin
                if (got_dat) begin why = "dirty data must not be returned"; return 0; end
            end
            else if (fin == UT_ST_UD) begin                      // SnpOnce(Fwd) keeps UD
                if (op == `CHIE_SNPONCE && !got_dat) begin why = "SnpOnce UD->UD needs SnpRespData_UD"; return 0; end
                if (op == `CHIE_SNPONCEFWD && got_dat) begin why = "SnpOnceFwd UD->UD: SnpResp_UD_Fwded_I"; return 0; end
            end
            else if (dirty_fwd) begin
                if (got_dat) begin why = "dirty passed to the requester: no data to Home"; return 0; end
            end
            else if (!got_dat || !pd) begin
                why = "a dirty line that stops being dirty must pass it to Home (SnpRespData_*_PD)"; return 0;
            end
        end
        else begin                                               // SC / UC
            automatic bit may = fwdop ? 1'b0 :
                                (op == `CHIE_SNPUNIQUESTASH) ? 1'b1 :
                                !ut_snp_has_rts(op) ? 1'b0 :
                                (s0 == UT_ST_UC) ? 1'b1 : rts;
            if (got_dat && !may) begin why = "clean line: data to Home not permitted here"; return 0; end
            if (!got_dat && s0 == UT_ST_SC && rts && ut_snp_has_rts(op)) begin
                why = "SC with RetToSrc=1: data required"; return 0;
            end
        end
        // Forwarding.
        if (fwdop) begin
            automatic logic [2:0] want;
            if (!got_fwd) begin
                if (!(op == `CHIE_SNPPREFERUNIQUEFWD && s0 == UT_ST_UD && got_dat && fin == UT_ST_I)) begin
                    why = "no data forwarded to the requester"; return 0;
                end
                return 1;                                        // Table 4-56: No Fwd, SnpRespData_I_PD
            end
            case (op)
                `CHIE_SNPCLEANFWD, `CHIE_SNPNOTSHAREDDIRTYFWD: want = `CHIE_COMP_RESP_SC;
                `CHIE_SNPONCEFWD:  want = `CHIE_COMP_RESP_I;
                `CHIE_SNPSHAREDFWD: want = (s0 == UT_ST_UD && fwd_resp == `CHIE_COMP_RESP_SD_PD)
                                           ? `CHIE_COMP_RESP_SD_PD : `CHIE_COMP_RESP_SC;
                `CHIE_SNPUNIQUEFWD: want = (s0 == UT_ST_UD) ? `CHIE_COMP_RESP_UD_PD : `CHIE_COMP_RESP_UC;
                default:            // SnpPreferUniqueFwd: Table 4-56 (invalidating) or 4-55
                    want = (fin == UT_ST_SC) ? `CHIE_COMP_RESP_SC :
                           (s0 == UT_ST_UD)  ? `CHIE_COMP_RESP_UD_PD : `CHIE_COMP_RESP_UC;
            endcase
            if (fwd_resp != want) begin
                why = $sformatf("forwarded CompData Resp=%03b, expected %03b", fwd_resp, want); return 0;
            end
            if (fwdstate != fwd_resp) begin
                why = $sformatf("FwdState=%03b does not match the forwarded Resp %03b", fwdstate, fwd_resp); return 0;
            end
        end
        else if (got_fwd) begin why = "data forwarded on a non-forwarding snoop"; return 0; end
        return 1;
    endfunction

    task automatic ut_s_snoop_op(input int k, input logic [4:0] op, input bit rts,
                                 input logic [11:0] stid, input logic [11:0] ftid);
        automatic bit          fwd = ut_snp_is_fwd(op);
        automatic ut_lstate_e  s0  = ut_s_st[k];
        bit          got_dat, got_fwd, f, ok;
        logic [2:0]  resp, fwd_resp, fwdstate;
        ut_lstate_e  fin;
        string       what, why;
        ut_info($sformatf("    %s rettosrc=%0d on %s", ut_snp_name(op), rts, ut_st_name(s0)));
        if (fwd) u_hnf.try_inject_snoop(op, stid, {1'b0, ut_s_line[k]}, 1'b0, UT_FWD_NID, ftid);
        else     u_hnf.try_inject_snoop(op, stid, {1'b0, ut_s_line[k]}, rts);
        // The response to Home: TXRSP, or TXDAT with data.
        begin
            int unsigned c = 0;
            int          ri = -1;
            got_dat = 1'b0;
            while (c < UT_TIMEOUT) begin
                foreach (ut_rsp_q[i]) if (ri < 0 && ut_rsp_q[i].txnid === stid) ri = i;
                foreach (ut_dat_q[i]) if (ut_dat_q[i].txnid === stid) got_dat = 1'b1;
                if (ri >= 0 || got_dat) break;
                @(posedge clk);
                c++;
            end
            if (ri < 0 && !got_dat) begin
                ut_fail($sformatf("%s on %s: no response in %0d cycles", ut_snp_name(op),
                                  ut_st_name(s0), UT_TIMEOUT));
                return;
            end
            // Forwarded data, if any (sent before the response to Home).
            got_fwd = 1'b0;
            if (fwd) ut_take_dat(ftid, got_fwd, 50);
            if (got_fwd) begin
                fwd_resp = ut_last_dat.resp;
                if (ut_last_dat.opcode !== `CHIE_COMPDATA)
                    ut_fail($sformatf("forwarded data opcode %s", ut_dat_name(ut_last_dat.opcode)));
                ut_check_fwd_ids(stid, ftid);
                ut_expect_line("forwarded CompData", ut_s_cache[k]);
            end
            if (ri >= 0) begin
                ut_last_rsp = ut_rsp_q[ri];
                ut_rsp_q.delete(ri);
                resp     = ut_last_rsp.resp;
                fwdstate = ut_last_rsp.fwdstate;
                what     = $sformatf("%s resp=%03b", ut_rsp_name(ut_last_rsp.opcode), resp);
                if (ut_last_rsp.opcode !== (got_fwd ? `CHIE_SNPRESPFWDED : `CHIE_SNPRESP))
                    ut_fail($sformatf("%s on %s: response %s", ut_snp_name(op), ut_st_name(s0), what));
            end
            else begin
                ut_take_dat(stid, f);
                resp     = ut_last_dat.resp;
                fwdstate = ut_last_dat.fwdstate[2:0];
                what     = $sformatf("%s resp=%03b", ut_dat_name(ut_last_dat.opcode), resp);
                if (ut_last_dat.opcode !== (got_fwd ? `CHIE_SNPRESPDATAFWDED : `CHIE_SNPRESPDATA))
                    ut_fail($sformatf("%s on %s: response %s", ut_snp_name(op), ut_st_name(s0), what));
                ut_expect_line({what, " data"}, ut_s_cache[k]);
            end
        end
        ok = ut_snp_legal(op, s0, rts, got_fwd, fwd_resp, got_dat, resp, fwdstate, fin, why);
        if (got_fwd) what = $sformatf("CompData resp=%03b + %s fwdstate=%03b", fwd_resp, what, fwdstate);
        if (ok) ut_pass($sformatf("%s on %s -> %s (legal, now %s)", ut_snp_name(op),
                                  ut_st_name(s0), what, ut_st_name(fin)));
        else    ut_fail($sformatf("%s rettosrc=%0d on %s -> %s: %s", ut_snp_name(op), rts,
                                  ut_st_name(s0), what, why));
        // Memory absorbs any snoop data sent to Home; the line follows the response.
        if (got_dat) ut_s_mem[k] = ut_s_cache[k];
        ut_s_st[k] = fin;
        repeat (30) @(posedge clk);
    endtask

    localparam int UT_N_SNP_OPS = 18;
    localparam logic [4:0] UT_S_SNP_OPS [UT_N_SNP_OPS] = '{
        `CHIE_SNPSHARED, `CHIE_SNPCLEAN, `CHIE_SNPONCE, `CHIE_SNPNOTSHAREDDIRTY,
        `CHIE_SNPUNIQUESTASH, `CHIE_SNPMAKEINVALIDSTASH, `CHIE_SNPUNIQUE, `CHIE_SNPCLEANSHARED,
        `CHIE_SNPCLEANINVALID, `CHIE_SNPMAKEINVALID, `CHIE_SNPQUERY, `CHIE_SNPPREFERUNIQUE,
        `CHIE_SNPSHAREDFWD, `CHIE_SNPCLEANFWD, `CHIE_SNPONCEFWD, `CHIE_SNPNOTSHAREDDIRTYFWD,
        `CHIE_SNPPREFERUNIQUEFWD, `CHIE_SNPUNIQUEFWD};

    // Snoop types this RTL implements (rnf_ip_features.svh).
    function automatic bit ut_snp_supported(input logic [4:0] op);
        case (op)
            `CHIE_SNPSHARED, `CHIE_SNPCLEAN, `CHIE_SNPUNIQUE, `CHIE_SNPCLEANSHARED,
            `CHIE_SNPCLEANINVALID, `CHIE_SNPMAKEINVALID:
                return 1'b1;
            `CHIE_SNPSHAREDFWD, `CHIE_SNPCLEANFWD, `CHIE_SNPONCEFWD, `CHIE_SNPNOTSHAREDDIRTYFWD,
            `CHIE_SNPPREFERUNIQUEFWD, `CHIE_SNPUNIQUEFWD:
`ifdef RNF_TB_HAS_FWD_SNOOPS
                return 1'b1;
`else
                return 1'b0;
`endif
            default:
`ifdef RNF_TB_HAS_EXT_SNOOPS
                return 1'b1;
`else
                return 1'b0;
`endif
        endcase
    endfunction

    task automatic ut_s_snoop(input int k, input int it);
        automatic logic [4:0] op;
        automatic bit         rts;
        do op = UT_S_SNP_OPS[$urandom_range(UT_N_SNP_OPS - 1)];
        while (!ut_snp_supported(op));
        rts = ut_snp_has_rts(op) ? $urandom_range(1) : 1'b0;
        ut_s_snoop_op(k, op, rts, 12'h100 + 12'(it), 12'h200 + 12'(it));
    endtask

    // Model line k: address, random memory image, state I.
    task automatic ut_s_init(input int k, input logic [39:0] line);
        ut_s_line[k] = line;
        ut_s_st[k]   = UT_ST_I;
        for (int j = 0; j < 16; j++) ut_s_mem[k][32*j +: 32] = $urandom;
        u_hnf.preload_line(line, ut_s_mem[k]);
    endtask

    // Bring model line k (state I) to `st` with plain CompData answers.
    task automatic ut_s_install(input int k, input ut_lstate_e st);
        automatic logic [39:0] a = ut_s_line[k];
        case (st)
            UT_ST_SC, UT_ST_UC: begin
                ut_respond(st == UT_ST_UC ? UT_COMPDATA_UC : UT_COMPDATA_SC);
                expect_load(a, ut_line_word(ut_s_mem[k], a));
                expect_req(`CHIE_READCLEAN, a, 1);
                expect_compack(ut_last_req);
                ut_s_cache[k] = ut_s_mem[k];
            end
            UT_ST_UD: begin
                automatic logic [63:0] w = {$urandom, $urandom};
                ut_respond(UT_COMPDATA_UC);
                do_store(a + 40'h10, w);
                expect_req(`CHIE_READUNIQUE, a, 1);
                expect_compack(ut_last_req);
                ut_s_cache[k] = ut_line_put(ut_s_mem[k], a + 40'h10, w);
                repeat (20) @(posedge clk);
            end
            default: ;
        endcase
        ut_s_st[k] = st;
    endtask

    // ── snoop_types / snoop_types_fwd ───────────────────────────────
    // Every snoop type the RN-F implements (Readme), from each of I, SC,
    // UC and UD, with RetToSrc 0 and 1 where the snoop allows it.  The
    // response is checked against the CHI-E tables (ut_snp_legal); then a
    // load and a store probe the state the line was left in (hit or
    // miss, silent store or upgrade) and the data.  The forwarding
    // snoops are a separate test so a failure there does not hide the
    // others.
    task automatic ut_snoop_types(input string name, input bit fwd_set);
        automatic int k = 0;
        localparam ut_lstate_e STS [4] = '{UT_ST_I, UT_ST_SC, UT_ST_UC, UT_ST_UD};
        ut_begin(name);
        process::self().srandom(7);
        for (int o = 0; o < UT_N_SNP_OPS; o++) begin
            automatic logic [4:0] op = UT_S_SNP_OPS[o];
            if (ut_snp_is_fwd(op) != fwd_set) continue;
            if (!ut_snp_supported(op)) continue;
            for (int r = 0; r <= (ut_snp_has_rts(op) ? 1 : 0); r++)
                foreach (STS[si]) begin
                    ut_info($sformatf("=== case %0d: %s rettosrc=%0d from %s ===",
                                      k, ut_snp_name(op), r, ut_st_name(STS[si])));
                    ut_s_init(k, UT_BASE + 40'h3_0000 + 40'(k * 'h40));
                    ut_s_install(k, STS[si]);
                    expect_quiet(20, "set-up done");
                    ut_s_snoop_op(k, op, r[0], 12'h100 + 12'(k), 12'h200 + 12'(k));
                    expect_quiet(20, "no other traffic after the snoop");
                    ut_s_load(k, ut_s_line[k] + 40'h10);        // state and data probe
                    expect_quiet(20, "load probe");
                    ut_s_store(k, ut_s_line[k] + 40'h28);
                    expect_quiet(20, "store probe");
                    ut_s_load(k, ut_s_line[k] + 40'h28);
                    k++;
                end
        end
        ut_info($sformatf("%0d cases", k));
        if (fwd_set) ut_pfu_fwd_excl(UT_BASE + 40'h3_0000 + 40'(k * 'h40));
        ut_finish();
    endtask

    // SnpPreferUniqueFwd inside an exclusive sequence (CHI-E Table 4-55):
    // after the LR the SC line is forwarded as CompData_SC and kept (SC),
    // and the SC still succeeds with an exclusive CleanUnique.
    task automatic ut_pfu_fwd_excl(input logic [39:0] c);
        ut_info("=== SnpPreferUniqueFwd during an exclusive sequence ===");
        u_hnf.preload_line(c, UT_LINE_A);
        ut_respond(UT_COMPDATA_SC, '0, UT_EXOK);
        ut_ret_valid = 1'b0;
        do_amo(c, `L15_AMO_OP_LR, 64'h0);
        repeat (2) @(posedge clk);
        expect_req(`CHIE_READCLEAN, c, 1);
        expect_compack(ut_last_req);
        ut_check_ret(c, ut_line_word(UT_LINE_A, c), "LR");
        ut_snoop_fwd(`CHIE_SNPPREFERUNIQUEFWD, c);
        expect_dat(`CHIE_COMPDATA, `CHIE_COMP_RESP_SC, UT_FWD_TXNID);
        ut_expect_line("forwarded CompData_SC", UT_LINE_A);
        ut_check_fwd_ids(UT_SNP_TXNID);
        expect_rsp(`CHIE_SNPRESPFWDED, `CHIE_SNP_RESP_SC, UT_SNP_TXNID);
        ut_expect_field("SnpRespFwded FwdState (SC)", ut_last_rsp.fwdstate, `CHIE_COMP_RESP_SC);
        repeat (50) @(posedge clk);
        ut_respond(UT_COMP_UC, '0, UT_EXOK);
        ut_ret_valid = 1'b0;
        do_amo(c, `L15_AMO_OP_SC, UT_DATA_1);
        repeat (2) @(posedge clk);
        expect_req(`CHIE_CLEANUNIQUE, c, 1);
        if (ut_last_req.excl !== 1'b1) ut_fail("SC: CleanUnique without Excl=1");
        expect_compack(ut_last_req);
        repeat (50) @(posedge clk);
        expect_load(c, {ut_line_word(UT_LINE_A, c)[63:32], UT_DATA_1[31:0]});
        expect_quiet(100, "line is UD after the SC");
    endtask

    task automatic ut_t_snoop_types();     ut_snoop_types("snoop_types",     1'b0); endtask
    task automatic ut_t_snoop_types_fwd(); ut_snoop_types("snoop_types_fwd", 1'b1); endtask

    // ── atomic_states ───────────────────────────────────────────────
    // Every AMO from every L1 state: 4 states (I, SC, UC, UD) x 9 opcodes
    // (AtomicLoad ADD/CLR/SET/EOR/SMAX/UMAX/SMIN/UMIN, AtomicSwap), one
    // line per case.  The L1.5 sends every AMO to Home as a far atomic
    // (SnpMe=1) and gives up its own copy first: SC / UC are dropped
    // silently, UD is written back with WriteBackFull.  master sends the
    // WriteBackFull before the atomic, rnf-dev after it; both are legal
    // (with SnpMe=1 Home snoops the requester), so the UD case accepts
    // either order.  Checked per case: the atomic request and its operand
    // (I / SC / UC via ut_atomic), the UD write-back carrying the dirty
    // word, the old value returned to the CPU, and that a later load
    // misses -- the RN-F kept no stale copy.
    // The HN-F responder does not model SnpMe (it does not snoop the
    // requester), so the UD store dirties word 0 and the AMO targets
    // word 4: the old value is Home's copy in either order.
    task automatic ut_t_atomic_states();
        localparam ut_lstate_e STS [4] = '{UT_ST_I, UT_ST_SC, UT_ST_UC, UT_ST_UD};
        localparam logic [`L15_AMO_OP_WIDTH-1:0] OPS [9] = '{
            `L15_AMO_OP_ADD, `L15_AMO_OP_AND, `L15_AMO_OP_OR,  `L15_AMO_OP_XOR,
            `L15_AMO_OP_MAX, `L15_AMO_OP_MAXU, `L15_AMO_OP_MIN, `L15_AMO_OP_MINU,
            `L15_AMO_OP_SWAP};
        localparam logic [6:0] OPC [9] = '{
            `CHIE_ATOMICLOAD_ADD,  `CHIE_ATOMICLOAD_CLR,  `CHIE_ATOMICLOAD_SET,
            `CHIE_ATOMICLOAD_EOR,  `CHIE_ATOMICLOAD_SMAX, `CHIE_ATOMICLOAD_UMAX,
            `CHIE_ATOMICLOAD_SMIN, `CHIE_ATOMICLOAD_UMIN, `CHIE_ATOMICSWAP};
        automatic int k = 0;
        ut_begin("atomic_states");
        foreach (STS[si])
            for (int o = 0; o < 9; o++) begin
                automatic logic [39:0] line = UT_BASE + 40'h2_8000 + 40'(k) * 40'h40;
                automatic logic [39:0] a    = line + 40'h20;
                ut_info($sformatf("=== case %0d: %s from %s ===", k, ut_req_name(OPC[o]),
                                  ut_st_name(STS[si])));
                u_hnf.preload_line(line, UT_LINE_B);
                case (STS[si])
                    UT_ST_SC: ut_install_clean(line, UT_LINE_B, 1'b0);
                    UT_ST_UC: ut_install_clean(line, UT_LINE_B, 1'b1);
                    UT_ST_UD: ut_install_ud(line, UT_LINE_B, UT_DATA_1);
                    default: ;
                endcase
                expect_quiet(20, "set-up done");
                if (STS[si] != UT_ST_UD)
                    ut_atomic(a, OPS[o], OPC[o]);
                else
                    ut_atomic_from_ud(line, a, OPS[o], OPC[o]);
                // The line was given up: the next load misses.
                ut_respond(UT_COMPDATA_SC);
                expect_load(line + 40'h08, ut_line_word(u_hnf.peek_line(line), line + 40'h08));
                expect_req(`CHIE_READCLEAN, line, 1);
                expect_compack(ut_last_req);
                expect_quiet(20, "load done");
                k++;
            end
        ut_info($sformatf("%0d cases", k));
        ut_finish();
    endtask

    // AMO on a UD line: WriteBackFull and the atomic, in either order, both
    // answered with the opcode default (CompDBIDResp; DBIDResp + CompData
    // from Home's copy).
    task automatic ut_atomic_from_ud(input logic [39:0]                 line,
                                     input logic [39:0]                 a,
                                     input logic [`L15_AMO_OP_WIDTH-1:0] amo_op,
                                     input logic [6:0]                  exp_opcode);
        ut_req_t wb, at;
        int      n_wb = 0, n_op = 0;
        ut_ret_valid = 1'b0;
        do_amo(a, amo_op, UT_AMO_OPERAND);
        ut_find_req(`CHIE_WRITEBACKFULL, line);
        wb = ut_last_req;
        ut_find_req(exp_opcode, a);
        at = ut_last_req;
        repeat (200) @(posedge clk);
        foreach (ut_dat_q[i]) begin
            if (ut_dat_q[i].txnid === wb.txnid && ut_dat_q[i].opcode === `CHIE_COPYBACKWRDATA) begin
                n_wb++;
                if (ut_dat_q[i].resp !== `CHIE_WRDATA_RESP_UD_PD)
                    ut_fail($sformatf("CopyBackWrData resp=%03b, expected UD_PD", ut_dat_q[i].resp));
            end
            if (ut_dat_q[i].txnid === at.txnid && ut_dat_q[i].opcode === `CHIE_NONCOPYBACKWRDATA)
                n_op++;
        end
        if (n_wb == 0) ut_fail("WriteBackFull: no CopyBackWrData");
        if (n_op == 0) ut_fail({ut_req_name(exp_opcode), ": no operand (NonCopyBackWrData)"});
        if (n_wb != 0 && n_op != 0)
            ut_pass($sformatf("WriteBackFull (%0d beats) and %s operand sent", n_wb,
                              ut_req_name(exp_opcode)));
        ut_dat_q = ut_dat_q.find(x) with (x.txnid !== wb.txnid && x.txnid !== at.txnid);
        // The write-back carried the dirty word into Home's copy.
        if (ut_line_word(u_hnf.peek_line(line), line) !== UT_DATA_1)
            ut_fail($sformatf("Home's copy after WriteBackFull: word 0 = 0x%016h, expected 0x%016h",
                              ut_line_word(u_hnf.peek_line(line), line), UT_DATA_1));
        else
            ut_pass("WriteBackFull carried the dirty word");
        ut_check_amo_ret(a);
    endtask

    task automatic ut_t_coherencystress();
        int unsigned seed  = 1;
        int unsigned iters = 200;
        void'($value$plusargs("UT_SEED=%d", seed));
        void'($value$plusargs("UT_ITERS=%d", iters));
        ut_begin("coherencystress");
        ut_info($sformatf("seed=%0d iterations=%0d (+UT_SEED / +UT_ITERS)", seed, iters));
        process::self().srandom(seed);
        for (int k = 0; k < UT_NLINES; k++)
            ut_s_init(k, UT_BASE + 40'h2_0000 + 40'(k * 'h40));
        for (int it = 0; it < iters && ut_err_cnt == 0; it++) begin
            automatic int          k  = $urandom_range(UT_NLINES - 1);
            automatic logic [39:0] a  = ut_s_line[k] + 40'($urandom_range(7) * 8);
            automatic int          op = $urandom_range(99);
            automatic ut_lstate_e  s0 = ut_s_st[k];
            u_hnf.set_response_delay(($urandom_range(3) == 0) ? $urandom_range(40) : 0);
            ut_info($sformatf("--- iter %0d: line %0d (%s) %s 0x%010h", it, k, ut_st_name(s0),
                              op < 35 ? "load" : op < 70 ? "store" : "snoop", a));
            if      (op < 35) ut_s_load(k, a);
            else if (op < 70) ut_s_store(k, a);
            else              ut_s_snoop(k, it);
            expect_quiet(30, $sformatf("iter %0d: no other traffic", it));
            ut_info($sformatf("    line %0d now %s", k, ut_st_name(ut_s_st[k])));
        end
        u_hnf.set_response_delay(0);
        ut_finish();
    endtask

    // Store to an SC line raced by an invalidating snoop, swept over the
    // snoop's delay after the store.  Per delay, on a fresh line:
    //   1. install the line SC from UT_LINE_A;
    //   2. preload Home's memory with UT_LINE_B -- another agent wrote the
    //      line, which is why Home snoops it -- so a stale copy shows;
    //   3. store UT_DATA_1, and SnpUnique the line `d` cycles later
    //      (d < 0: the snoop goes first, the store |d| cycles later).
    //      The store's upgrade decision is faster than snoop processing,
    //      so the window case needs the snoop to arrive first.
    // Requests get the responder's opcode defaults (CleanUnique -> Comp_UC,
    // ReadUnique -> CompData from memory), since which one the RN-F sends
    // depends on where the snoop lands.  Each delay is classified:
    //   before  : snoop handled before the upgrade was decided -> ReadUnique
    //   window  : SnpResp_I sent BEFORE the CleanUnique left -- the
    //             <I,CleanUnique> race of cg_req_issuance
    //   crossed : SnpResp_I after the CleanUnique left, before its CompAck
    //   after   : store already complete (UD) -> SnpRespData_I_PD
    // and checked: the stored word reads back UT_DATA_1, and the rest of
    // the line comes from Home's copy (UT_LINE_B) unless the RN-F itself
    // wrote the line back (after).  In window / crossed the RN-F answered
    // SnpResp_I, so it must re-read the line (CHI-E.b Table 4-38: the
    // CleanUnique ends UCE) with a ReadUnique before using it.
    // Delays -16..24 step 1, then 32..128 step 16, to reach every class.
    task automatic ut_t_cleanunique_race();
        int n_before = 0, n_window = 0, n_crossed = 0, n_after = 0, n_other = 0;
        ut_begin("cleanunique_race");
        for (int i = 0; i < 48; i++) begin
            automatic int          d = (i <= 40) ? i - 16 : 32 + 16 * (i - 41);
            automatic logic [39:0] a = UT_BASE + 40'h2_0000 + 40'(i) * 40'h40;
            automatic time t_cu = 0, t_ru = 0, t_sr = 0, t_ack = 0;
            automatic bit  snp_dataless = 0, snp_data = 0;
            automatic logic [2:0] sr_resp = '0;
            automatic string cls;
            ut_install_clean(a, UT_LINE_A, 1'b0);
            u_hnf.preload_line(a, UT_LINE_B);
            ut_clear_queues();
            fork
                begin
                    if (d < 0) repeat (-d) @(posedge clk);
                    do_store(a, UT_DATA_1);
                end
                begin
                    if (d > 0) repeat (d) @(posedge clk);
                    ut_snoop(`CHIE_SNPUNIQUE, a);
                end
            join
            repeat (400) @(posedge clk);

            // Classify from the flits since the store.
            foreach (ut_req_q[j]) if (ut_line(ut_req_q[j].addr) == ut_line(a)) begin
                if (ut_req_q[j].opcode == `CHIE_CLEANUNIQUE && t_cu == 0) t_cu = ut_req_q[j].t;
                if (ut_req_q[j].opcode == `CHIE_READUNIQUE  && t_ru == 0) t_ru = ut_req_q[j].t;
            end
            foreach (ut_rsp_q[j]) begin
                if (ut_rsp_q[j].opcode == `CHIE_SNPRESP && ut_rsp_q[j].txnid == UT_SNP_TXNID) begin
                    snp_dataless = 1; t_sr = ut_rsp_q[j].t; sr_resp = ut_rsp_q[j].resp;
                end
                if (ut_rsp_q[j].opcode == `CHIE_COMPACK && t_cu != 0 && t_ack == 0 &&
                    ut_rsp_q[j].t > t_cu)
                    t_ack = ut_rsp_q[j].t;
            end
            foreach (ut_dat_q[j])
                if (ut_dat_q[j].opcode == `CHIE_SNPRESPDATA && ut_dat_q[j].txnid == UT_SNP_TXNID) begin
                    snp_data = 1; t_sr = ut_dat_q[j].t;
                end

            if      (snp_data)                                   begin cls = "after";   n_after++;   end
            else if (snp_dataless && t_cu == 0 && t_ru != 0)     begin cls = "before";  n_before++;  end
            else if (snp_dataless && t_cu != 0 && t_sr < t_cu)   begin cls = "window";  n_window++;  end
            else if (snp_dataless && t_cu != 0)                  begin cls = "crossed"; n_crossed++; end
            else                                                 begin cls = "other";   n_other++;   end
            ut_info($sformatf("  delay %3d: %-7s  CleanUnique@%0t ReadUnique@%0t SnpResp@%0t CompAck@%0t",
                              d, cls, t_cu, t_ru, t_sr, t_ack));

            if (cls == "other")
                ut_fail($sformatf("delay %0d: no snoop response, or no request for the store", d));
            if (snp_dataless && sr_resp !== `CHIE_SNP_RESP_I)
                ut_fail($sformatf("delay %0d: SnpUnique on a clean line answered resp=%03b, expected I", d, sr_resp));
            // Lost the line before the upgrade completed: must re-read it.
            if ((cls == "window" || cls == "crossed") && !(t_ru > t_cu))
                ut_fail($sformatf("delay %0d (%s): no ReadUnique after the CleanUnique -- the line given up with SnpResp_I was reused", d, cls));

            // Data: the store survives; the rest of the line is Home's copy
            // unless the RN-F wrote the line back itself.
            expect_load(a, UT_DATA_1);
            expect_load(a + 40'h08, ut_line_word(snp_data ? UT_LINE_A : UT_LINE_B, a + 40'h08));
            repeat (100) @(posedge clk);
            ut_clear_queues();
        end
        ut_info($sformatf("cleanunique_race: before=%0d window=%0d crossed=%0d after=%0d",
                          n_before, n_window, n_crossed, n_after));
        if (n_window == 0)
            ut_info("cleanunique_race: no delay put the snoop before the CleanUnique left (window not reached)");
        if (n_crossed == 0)
            ut_fail("cleanunique_race: no delay crossed the snoop with the pending CleanUnique");
        ut_finish();
    endtask

    // Same race as cleanunique_race, but the CleanUnique is held in the
    // RN-F's link layer by withholding TXREQ link credits, the way a
    // congested interconnect would.  Per delay, on a fresh line:
    //   1. install the line SC from UT_LINE_A; Home now holds UT_LINE_B;
    //   2. allow one TXREQ credit, stop granting, and spend it with a
    //      load miss to another line -- the RN-F now has no credit;
    //   3. store UT_DATA_1: the L1.5 decides the upgrade, and the
    //      CleanUnique waits in rnf_link;
    //   4. SnpUnique the line `d` cycles after the store;
    //   5. grant credits again UT_CRD_HOLD cycles after the store.
    // Classes and checks as in cleanunique_race.  Here "window" (SnpResp_I
    // before the CleanUnique left) is the <I,CleanUnique> bin: the RN-F
    // must then follow Comp_UC with a ReadUnique (CHI-E.b Table 4-38),
    // never use the line it gave up.
    localparam int UT_CRD_HOLD = 120;
    task automatic ut_t_cleanunique_credit_race();
        int n_before = 0, n_window = 0, n_crossed = 0, n_after = 0, n_other = 0;
        ut_begin("cleanunique_credit_race");
        // The RN-F holds up to 15 request credits and returns them only
        // with LCrdReturn: spend them with loads, then grant at most one.
        u_hnf.set_req_credit_limit(1);
        u_hnf.set_req_credit_hold(1'b1);
        for (int k = 0; k < 16 && u_hnf.req_crd_cnt != 0; k++) begin
            automatic logic [39:0] c = UT_BASE + 40'h7_0000 + 40'(k) * 40'h40;
            u_hnf.preload_line(c, UT_LINE_A);
            expect_load(c, ut_line_word(UT_LINE_A, c));
            repeat (5) @(posedge clk);
        end
        if (u_hnf.req_crd_cnt != 0)
            ut_fail($sformatf("could not drain the RN-F's TXREQ credits (%0d left)", u_hnf.req_crd_cnt));
        u_hnf.set_req_credit_hold(1'b0);
        repeat (20) @(posedge clk);
        ut_clear_queues();
        for (int i = 0; i < 24; i++) begin
            automatic int          d = -8 + 6 * i;            // -8 .. 130
            automatic logic [39:0] a = UT_BASE + 40'h3_0000 + 40'(i) * 40'h40;
            automatic logic [39:0] b = UT_BASE + 40'h5_0000 + 40'(i) * 40'h40;
            automatic time t_cu = 0, t_ru = 0, t_sr = 0, t_ack = 0, t_st = 0;
            automatic bit  snp_dataless = 0, snp_data = 0;
            automatic logic [2:0] sr_resp = '0;
            automatic string cls;
            ut_install_clean(a, UT_LINE_A, 1'b0);
            u_hnf.preload_line(a, UT_LINE_B);
            u_hnf.preload_line(b, UT_LINE_A);

            // Spend the one credit the RN-F holds.
            repeat (20) @(posedge clk);
            u_hnf.set_req_credit_hold(1'b1);
            expect_load(b, ut_line_word(UT_LINE_A, b));
            repeat (5) @(posedge clk);
            if (u_hnf.req_crd_cnt != 0)
                ut_fail($sformatf("delay %0d: RN-F still holds %0d TXREQ credits", d, u_hnf.req_crd_cnt));
            ut_clear_queues();

            t_st = $time;
            fork
                begin
                    if (d < 0) repeat (-d) @(posedge clk);
                    do_store(a, UT_DATA_1);
                end
                begin
                    if (d > 0) repeat (d) @(posedge clk);
                    ut_snoop(`CHIE_SNPUNIQUE, a);
                end
                begin
                    repeat (UT_CRD_HOLD + (d < 0 ? -d : 0)) @(posedge clk);
                    u_hnf.set_req_credit_hold(1'b0);
                end
            join
            repeat (400) @(posedge clk);

            foreach (ut_req_q[j]) if (ut_line(ut_req_q[j].addr) == ut_line(a)) begin
                if (ut_req_q[j].opcode == `CHIE_CLEANUNIQUE && t_cu == 0) t_cu = ut_req_q[j].t;
                if (ut_req_q[j].opcode == `CHIE_READUNIQUE  && t_ru == 0) t_ru = ut_req_q[j].t;
            end
            foreach (ut_rsp_q[j]) begin
                if (ut_rsp_q[j].opcode == `CHIE_SNPRESP && ut_rsp_q[j].txnid == UT_SNP_TXNID) begin
                    snp_dataless = 1; t_sr = ut_rsp_q[j].t; sr_resp = ut_rsp_q[j].resp;
                end
                if (ut_rsp_q[j].opcode == `CHIE_COMPACK && t_cu != 0 && t_ack == 0 &&
                    ut_rsp_q[j].t > t_cu)
                    t_ack = ut_rsp_q[j].t;
            end
            foreach (ut_dat_q[j])
                if (ut_dat_q[j].opcode == `CHIE_SNPRESPDATA && ut_dat_q[j].txnid == UT_SNP_TXNID) begin
                    snp_data = 1; t_sr = ut_dat_q[j].t;
                end

            if      (snp_data)                                   begin cls = "after";   n_after++;   end
            else if (snp_dataless && t_cu == 0 && t_ru != 0)     begin cls = "before";  n_before++;  end
            else if (snp_dataless && t_cu != 0 && t_sr < t_cu)   begin cls = "window";  n_window++;  end
            else if (snp_dataless && t_cu != 0)                  begin cls = "crossed"; n_crossed++; end
            else                                                 begin cls = "other";   n_other++;   end
            ut_info($sformatf("  delay %3d: %-7s  CleanUnique@+%0t ReadUnique@+%0t SnpResp@+%0t CompAck@+%0t",
                              d, cls, t_cu ? t_cu - t_st : 0, t_ru ? t_ru - t_st : 0,
                              t_sr ? t_sr - t_st : 0, t_ack ? t_ack - t_st : 0));

            if (cls == "other")
                ut_fail($sformatf("delay %0d: no snoop response, or no request for the store", d));
            if (snp_dataless && sr_resp !== `CHIE_SNP_RESP_I)
                ut_fail($sformatf("delay %0d: SnpUnique on a clean line answered resp=%03b, expected I", d, sr_resp));
            if ((cls == "window" || cls == "crossed") && !(t_ru > t_cu))
                ut_fail($sformatf("delay %0d (%s): no ReadUnique after the CleanUnique -- the line given up with SnpResp_I was reused", d, cls));

            expect_load(a, UT_DATA_1);
            expect_load(a + 40'h08, ut_line_word(snp_data ? UT_LINE_A : UT_LINE_B, a + 40'h08));
            repeat (100) @(posedge clk);
            ut_clear_queues();
        end
        u_hnf.set_req_credit_hold(1'b0);
        u_hnf.set_req_credit_limit(15);
        ut_info($sformatf("cleanunique_credit_race: before=%0d window=%0d crossed=%0d after=%0d",
                          n_before, n_window, n_crossed, n_after));
        if (n_window == 0)
            ut_fail("cleanunique_credit_race: no delay answered the snoop while the CleanUnique was held (window not reached)");
        ut_finish();
    endtask

    // ── snp_wb_conflict ─────────────────────────────────────────────
    // Two snoops to a line whose WriteBackFull is waiting for its
    // CompDBIDResp.  The first takes the dirty data from the write-back
    // (SnpRespData_I_PD) and invalidates it in the request register; the
    // second must then find no data: a dataless SnpResp_I, not a second
    // SnpRespData_I_PD with the same dirty line.  The write-back then
    // completes with CopyBackWrData Resp=I and no bytes enabled.
    //   round 0: SnpUnique, then SnpUnique
    //   round 1: SnpCleanInvalid, then SnpShared with RetToSrc=1
    //   round 2: SnpMakeInvalid (dataless, discards the data), then SnpUnique
    localparam logic [11:0] UT_SNP_TXNID2 = 12'h022;

    task automatic ut_swc_round(input logic [39:0] a,
                                input logic [4:0]  snp1, input logic [4:0] snp2,
                                input logic        rts2);
        ut_req_t wb;
        ut_info($sformatf("--- line 0x%010h: %s, then %s%s ---", a,
                          snp1 == `CHIE_SNPUNIQUE ? "SnpUnique" :
                          snp1 == `CHIE_SNPMAKEINVALID ? "SnpMakeInvalid" : "SnpCleanInvalid",
                          snp2 == `CHIE_SNPUNIQUE ? "SnpUnique" : "SnpShared",
                          rts2 ? " (RetToSrc=1)" : ""));
        ut_install_ud(a, UT_LINE_A, UT_DATA_1);
        for (int k = 0; k < `L15_WAY_COUNT; k++)
            ut_respond(UT_COMPDATA_SC, UT_LINE_B);   // the same-set loads
        ut_respond(UT_HOLD);                         // WriteBackFull: no CompDBIDResp yet
        do_set_conflict(a);
        ut_find_req(`CHIE_WRITEBACKFULL, a);
        wb = ut_last_req;
        repeat (20) @(posedge clk);
        ut_clear_queues();                           // the same-set loads' traffic

        // First snoop: the dirty data, from the pending write-back
        // (SnpMakeInvalid: dataless SnpResp_I, the data is discarded).
        ut_snoop(snp1, a);
        if (snp1 == `CHIE_SNPMAKEINVALID)
            expect_rsp(`CHIE_SNPRESP, `CHIE_SNP_RESP_I, UT_SNP_TXNID);
        else begin
            expect_dat(`CHIE_SNPRESPDATA, `CHIE_SNP_RESP_I_PD, UT_SNP_TXNID);
            expect_dat_word(a[5:0], UT_DATA_1);
        end

        // Second snoop right after: the data has gone with the first.
        ut_info($sformatf("inject second snoop opcode=0x%02h addr=0x%010h rettosrc=%0d",
                          snp2, a, rts2));
        u_hnf.try_inject_snoop(snp2, UT_SNP_TXNID2, {1'b0, a}, rts2);
        repeat (100) @(posedge clk);
        if (ut_dat_q.size() != 0 && ut_dat_q[0].txnid === UT_SNP_TXNID2) begin
            ut_fail($sformatf("second snoop got %s Resp=%03b with data -- the first snoop already took or discarded the write-back data",
                              ut_dat_name(ut_dat_q[0].opcode), ut_dat_q[0].resp));
            while (ut_dat_q.size() != 0 && ut_dat_q[0].txnid === UT_SNP_TXNID2)
                void'(ut_dat_q.pop_front());
        end
        else
            expect_rsp(`CHIE_SNPRESP, `CHIE_SNP_RESP_I, UT_SNP_TXNID2);

        // Release the write-back: CopyBackWrData with Resp=I, no data.
        u_hnf.send_rsp_flit(u_hnf.build_comp(wb.txnid, `CHIE_COMPDBIDRESP, 3'b000));
        expect_dat(`CHIE_COPYBACKWRDATA, `CHIE_WRDATA_RESP_I, wb.txnid, 1'b0);
        if (ut_last_line_be !== '0)
            ut_fail($sformatf("CopyBackWrData after the snoop: byte enables 0x%016h, expected none",
                              ut_last_line_be));
        else
            ut_pass("CopyBackWrData after the snoop carries no bytes");
        expect_quiet(100, "write-back done");
    endtask

    // The same two snoops, but the WriteBackFull has not left the RN-F
    // yet: TXREQ link credit is withheld, so the write-back waits in the
    // response encoder (writeback_pending, rx_control pending_wb_match)
    // and never reaches the request register.
    //   1. install the line UD; fill the rest of its set with 3 loads;
    //   2. limit the RN-F to one TXREQ credit, stop granting, spend it;
    //   3. grant one credit, for the ReadClean of a 4th same-set load:
    //      its fill evicts the line, and the WriteBackFull waits for credit;
    //   4. first snoop, then the second, while the write-back waits;
    //   5. grant credits again.
    // The first snoop must take the dirty data (SnpRespData_I_PD;
    // SnpMakeInvalid: SnpResp_I, the data discarded), the second must get
    // SnpResp_I.  Afterwards the RN-F may cancel the write-back or send
    // it, but a WriteBackFull that does go out must be completed with
    // CopyBackWrData Resp=I and no bytes: the line is no longer the RN-F's.
    localparam int UT_SWC_PEND_WAIT = 500;
    int ut_swc_late_hits = 0;
    always @(posedge clk)
        if (u_dut.rnf_cache.rx_control.state == `RX_STATE_WAITING_SNP_ACK &&
            !u_dut.rnf_cache.rx_control.msg_ack &&
            u_dut.rnf_cache.rx_control.pending_wb_match &&
            !u_dut.rnf_cache.rx_control.msg_header_ack_received)
            ut_swc_late_hits++;
    // `crd_base`: fresh lines (none in the set of `a`) for spending credits.
    task automatic ut_swc_pending_round(input logic [39:0] a,
                                        input logic [4:0]  snp1, input logic [4:0] snp2,
                                        input logic        rts2, input logic [39:0] crd_base);
        automatic logic [39:0] stride = 40'(`L15_CACHELINE_BYTES) << (`L15_CACHE_INDEX_WIDTH);
        automatic logic [39:0] c4     = a + `L15_WAY_COUNT * stride;
        automatic int unsigned c      = 0;
        automatic int          n_wb   = 0;
        ut_info($sformatf("--- line 0x%010h, write-back held for TXREQ credit: %s, then %s%s ---", a,
                          snp1 == `CHIE_SNPUNIQUE ? "SnpUnique" :
                          snp1 == `CHIE_SNPMAKEINVALID ? "SnpMakeInvalid" : "SnpCleanInvalid",
                          snp2 == `CHIE_SNPUNIQUE ? "SnpUnique" : "SnpShared",
                          rts2 ? " (RetToSrc=1)" : ""));
        ut_install_ud(a, UT_LINE_A, UT_DATA_1);
        for (int k = 1; k < `L15_WAY_COUNT; k++) begin
            automatic logic [39:0] ck = a + k * stride;
            u_hnf.preload_line(ck, UT_LINE_B);
            expect_load(ck, ut_line_word(UT_LINE_B, ck));
        end
        u_hnf.preload_line(c4, UT_LINE_B);

        // Take the RN-F's TXREQ credits away: at most one is granted, and
        // it is spent with loads to unrelated lines.
        u_hnf.set_req_credit_limit(1);
        u_hnf.set_req_credit_hold(1'b1);
        for (int k = 0; k < 16 && u_hnf.req_crd_cnt != 0; k++) begin
            automatic logic [39:0] d = crd_base + 40'(k) * 40'h40;
            u_hnf.preload_line(d, UT_LINE_A);
            expect_load(d, ut_line_word(UT_LINE_A, d));
            repeat (5) @(posedge clk);
        end
        if (u_hnf.req_crd_cnt != 0)
            ut_fail($sformatf("could not drain the RN-F's TXREQ credits (%0d left)", u_hnf.req_crd_cnt));
        // One credit, for the evicting load's ReadClean: the L1.5 evicts
        // the line when that fill returns, and the write-back finds none.
        u_hnf.set_req_credit_hold(1'b0);
        while (u_hnf.req_crd_cnt == 0) @(posedge clk);
        u_hnf.set_req_credit_hold(1'b1);
        repeat (20) @(posedge clk);
        ut_clear_queues();

        fork
            // The evicting load: completes once credits are granted again.
            expect_load(c4, ut_line_word(UT_LINE_B, c4));
            begin
                while (!u_dut.rnf_cache.response_encoder.writeback_pending && c < UT_SWC_PEND_WAIT) begin
                    @(posedge clk); c++;
                end
                if (!u_dut.rnf_cache.response_encoder.writeback_pending)
                    ut_fail($sformatf("the write-back of 0x%010h never waited in the response encoder", a));
                else
                    ut_pass($sformatf("write-back waiting in the response encoder after %0d cycles", c));
                repeat (10) @(posedge clk);
                foreach (ut_req_q[j])
                    if (ut_req_q[j].opcode == `CHIE_WRITEBACKFULL)
                        ut_fail($sformatf("WriteBackFull to 0x%010h left without a TXREQ credit",
                                          ut_req_q[j].addr));
                // The evicting load's ReadClean and CompAck went out before
                // the snoops: check them now, out of the snoops' way.
                ut_find_req(`CHIE_READCLEAN, c4);
                expect_compack(ut_last_req);

                ut_snoop(snp1, a);
                if (snp1 == `CHIE_SNPMAKEINVALID)
                    expect_rsp(`CHIE_SNPRESP, `CHIE_SNP_RESP_I, UT_SNP_TXNID);
                else begin
                    expect_dat(`CHIE_SNPRESPDATA, `CHIE_SNP_RESP_I_PD, UT_SNP_TXNID);
                    expect_dat_word(a[5:0], UT_DATA_1);
                end

                ut_info($sformatf("inject second snoop opcode=0x%02h addr=0x%010h rettosrc=%0d",
                                  snp2, a, rts2));
                u_hnf.try_inject_snoop(snp2, UT_SNP_TXNID2, {1'b0, a}, rts2);
                repeat (100) @(posedge clk);
                if (ut_dat_q.size() != 0 && ut_dat_q[0].txnid === UT_SNP_TXNID2) begin
                    ut_fail($sformatf("second snoop got %s Resp=%03b with data -- the first snoop already took or discarded the write-back data",
                                      ut_dat_name(ut_dat_q[0].opcode), ut_dat_q[0].resp));
                    while (ut_dat_q.size() != 0 && ut_dat_q[0].txnid === UT_SNP_TXNID2)
                        void'(ut_dat_q.pop_front());
                end
                else
                    expect_rsp(`CHIE_SNPRESP, `CHIE_SNP_RESP_I, UT_SNP_TXNID2);

                u_hnf.set_req_credit_hold(1'b0);
            end
        join
        repeat (300) @(posedge clk);

        // The evicting load's ReadClean, and the write-back if it was sent.
        foreach (ut_req_q[j])
            if (ut_req_q[j].opcode == `CHIE_WRITEBACKFULL && ut_line(ut_req_q[j].addr) == ut_line(a))
                n_wb++;
        if (n_wb == 0)
            ut_pass("write-back cancelled by the snoop");
        else begin
            ut_find_req(`CHIE_WRITEBACKFULL, a);
            expect_dat(`CHIE_COPYBACKWRDATA, -1, ut_last_req.txnid, 1'b0);
            if (ut_last_dat.opcode !== `CHIE_COPYBACKWRDATA)
                ;   // expect_dat has reported it
            else if (ut_last_dat.resp !== `CHIE_WRDATA_RESP_I || ut_last_line_be !== '0)
                ut_fail($sformatf("write-back sent after the snoop: CopyBackWrData Resp=%03b, byte enables 0x%016h -- expected Resp=I and no bytes, the line is no longer the RN-F's",
                                  ut_last_dat.resp, ut_last_line_be));
            else
                ut_pass("write-back sent after the snoop carries Resp=I and no bytes");
        end
        expect_quiet(100, "write-back done");
    endtask

    // The snoop reaches the L1.5 before the write-back exists.  An NC
    // store to a UD line runs through the L1.5 pipeline in several passes:
    // the first writes the line back (WriteBackFull), a later one sends
    // the WriteNoSnpPtl.  A snoop to the line that rx_control offers in
    // the first pass is not taken (the pipeline is busy), and the next
    // cycle the write-back appears in the response encoder.  rx_control
    // must then withdraw the snoop (WAITING_SNP_ACK, pending_wb_match &&
    // !msg_header_ack_received; ut_swc_late_hits counts it) and answer
    // it from the write-back data.
    // The window is a cycle or two, so each attempt uses a fresh UD line
    // and starts the NC store `dly` cycles after sending the snoop (the
    // snoop needs a few cycles to reach rx_control); the attempts run
    // until one meets the window (none: FAIL).  Whatever
    // the timing, each attempt must give:
    //   * the snoop: SnpRespData_I_PD with the dirty word, or SnpResp_I
    //     (SnpMakeInvalid: always SnpResp_I, the data discarded);
    //   * the dirty line exactly once to Home: in the SnpRespData or in
    //     a CopyBackWrData UD_PD (not both); any other CopyBackWrData
    //     Resp=I with no bytes (SnpMakeInvalid: never a SnpRespData);
    //   * the WriteNoSnpPtl with the NC store's bytes.
    localparam int UT_SWC_NCST_TRIES = 24;

    task automatic ut_swc_ncst_try(input logic [39:0] a, input logic [4:0] snp,
                                   input int dly, output bit hit);
        automatic int          h0       = ut_swc_late_hits;
        automatic logic [39:0] st_a     = a + 40'h8;
        automatic bit          snp_data = 1'b0, wb_data = 1'b0, found;
        automatic int          n_wb     = 0;
        automatic ut_req_t     wb, wr;
        ut_install_ud(a, UT_LINE_A, UT_DATA_1);
        repeat (20) @(posedge clk);
        ut_clear_queues();
        // The memory oracle merges an NC store into its line image when the
        // L1.5 takes it, and then expects it in any data the RN-F sends for
        // the line.  Here the snoop legitimately carries the dirty line
        // without it (the NC store bypasses the cache and follows the
        // write-back as its own WriteNoSnpPtl), so the oracle skips this
        // line; the data checks below cover it instead.
        exerciser_touched[ut_line(a)] = 1'b1;
        // Default HN-F answers: CompDBIDResp for the write-back,
        // DBIDResp + Comp for the WriteNoSnpPtl.
        fork
            u_hnf.try_inject_snoop(snp, UT_SNP_TXNID, {1'b0, a}, 1'b0);
            begin
                repeat (dly) @(posedge clk);
                do_store_nc(st_a, UT_DATA_2);
            end
        join
        repeat (300) @(posedge clk);
        hit = (ut_swc_late_hits != h0);
        ut_info($sformatf("  NC store %0d cycles after the snoop: %s", dly,
                          hit ? "withdrawn in WAITING_SNP_ACK (write-back first)" : "other path"));

        // The snoop's answer.
        foreach (ut_dat_q[i]) if (ut_dat_q[i].txnid === UT_SNP_TXNID) snp_data = 1'b1;
        if (snp_data) begin
            ut_take_dat(UT_SNP_TXNID, found);
            if (snp == `CHIE_SNPMAKEINVALID || ut_last_dat.opcode !== `CHIE_SNPRESPDATA ||
                ut_last_dat.resp !== `CHIE_SNP_RESP_I_PD)
                ut_fail($sformatf("snoop 0x%02h to 0x%010h: got %s Resp=%03b, expected %s",
                                  snp, a, ut_dat_name(ut_last_dat.opcode), ut_last_dat.resp,
                                  snp == `CHIE_SNPMAKEINVALID ? "SnpResp_I" : "SnpRespData_I_PD or SnpResp_I"));
            else
                expect_dat_word(a[5:0], UT_DATA_1);
        end
        else
            expect_rsp(`CHIE_SNPRESP, `CHIE_SNP_RESP_I, UT_SNP_TXNID);

        // The write-back, if it went out.
        foreach (ut_req_q[i])
            if (ut_req_q[i].opcode == `CHIE_WRITEBACKFULL && ut_line(ut_req_q[i].addr) == ut_line(a))
                n_wb++;
        if (n_wb > 1)
            ut_fail($sformatf("%0d WriteBackFulls for 0x%010h", n_wb, a));
        if (n_wb != 0) begin
            ut_find_req(`CHIE_WRITEBACKFULL, a);
            wb = ut_last_req;
            ut_take_dat(wb.txnid, found);
            if (!found)
                ut_fail($sformatf("no CopyBackWrData for the WriteBackFull to 0x%010h", a));
            else if (ut_last_dat.resp === `CHIE_WRDATA_RESP_UD_PD) begin
                wb_data = 1'b1;
                ut_expect_line("CopyBackWrData UD_PD", ut_line_put(UT_LINE_A, a, UT_DATA_1));
            end
            else if (ut_last_dat.resp !== `CHIE_WRDATA_RESP_I || ut_last_line_be !== '0)
                ut_fail($sformatf("CopyBackWrData 0x%010h: Resp=%03b, byte enables 0x%016h -- expected UD_PD with the line, or I with no bytes",
                                  a, ut_last_dat.resp, ut_last_line_be));
            else
                ut_pass("CopyBackWrData Resp=I, no bytes");
        end
        if (snp != `CHIE_SNPMAKEINVALID) begin
            if (snp_data && wb_data)
                ut_fail($sformatf("dirty line 0x%010h sent twice: in the SnpRespData and in the CopyBackWrData", a));
            else if (!snp_data && !wb_data)
                ut_fail($sformatf("dirty line 0x%010h lost: neither the snoop nor a write-back carried it", a));
            else
                ut_pass($sformatf("dirty line sent once, in the %s", snp_data ? "SnpRespData" : "CopyBackWrData"));
        end

        // The NC store.
        ut_find_req(`CHIE_WRITENOSNPPTL, st_a);
        wr = ut_last_req;
        ut_take_dat(wr.txnid, found);
        if (!found) ut_fail("no NonCopyBackWrData for the WriteNoSnpPtl");
        else        ut_check_partial_write(st_a[5:0], UT_DATA_2, "WriteNoSnpPtl data");
        repeat (50) @(posedge clk);
        ut_clear_queues();
    endtask

    task automatic ut_swc_ncst_round(input logic [39:0] base, input logic [4:0] snp);
        automatic bit hit = 1'b0;
        ut_info($sformatf("--- %s during an NC store that writes the UD line back: snoop offered before the write-back exists ---",
                          snp == `CHIE_SNPMAKEINVALID ? "SnpMakeInvalid" : "SnpUnique"));
        for (int k = 0; k < UT_SWC_NCST_TRIES && !hit; k++)
            ut_swc_ncst_try(base + 40'(k) * 40'h40, snp, k, hit);
        if (hit)
            ut_pass("snoop met the write-back in WAITING_SNP_ACK");
        else
            ut_fail($sformatf("no NC store delay 0..%0d made the snoop meet the write-back in WAITING_SNP_ACK -- the case is not tested",
                              UT_SWC_NCST_TRIES - 1));
    endtask

    task automatic ut_t_snp_wb_conflict();
        ut_begin("snp_wb_conflict");
        // Write-back in the request register, waiting for CompDBIDResp.
        ut_swc_round(UT_BASE + 40'h1_6000, `CHIE_SNPUNIQUE,       `CHIE_SNPUNIQUE, 1'b0);
        ut_swc_round(UT_BASE + 40'h1_6040, `CHIE_SNPCLEANINVALID, `CHIE_SNPSHARED, 1'b1);
        ut_swc_round(UT_BASE + 40'h1_6080, `CHIE_SNPMAKEINVALID,  `CHIE_SNPUNIQUE, 1'b0);
        // Write-back still in the response encoder, no TXREQ credit.
        // (the RN-F is then left with at most one TXREQ credit until the end)
        ut_swc_pending_round(UT_BASE + 40'h1_60c0, `CHIE_SNPUNIQUE,       `CHIE_SNPUNIQUE, 1'b0,
                             UT_BASE + 40'h9_0800);
        ut_swc_pending_round(UT_BASE + 40'h1_6100, `CHIE_SNPCLEANINVALID, `CHIE_SNPSHARED, 1'b1,
                             UT_BASE + 40'h9_0c00);
        ut_swc_pending_round(UT_BASE + 40'h1_6140, `CHIE_SNPMAKEINVALID,  `CHIE_SNPUNIQUE, 1'b0,
                             UT_BASE + 40'h9_1000);
        u_hnf.set_req_credit_limit(15);
        // Snoop offered to the L1.5 before the write-back exists.
        ut_swc_ncst_round(UT_BASE + 40'h1_a400, `CHIE_SNPUNIQUE);
        ut_swc_ncst_round(UT_BASE + 40'h1_ac00, `CHIE_SNPMAKEINVALID);
        ut_finish();
    endtask

    // ── rx_buffer_fill ──────────────────────────────────────────────
    // Fill rx_control's RXSNP and RXRSP input buffers.  A flit leaves its
    // buffer for rx_control's input register only while rx_control is
    // idle, and the RN-F returns the link credit as soon as the slot is
    // free; so with the first flit being processed, the next
    // RNF_LCRD_RX{SNP,RSP}_MAX_VALUE flits wait in the buffer.
    //   phase 1: four snoops back to back (UD, SC with RetToSrc, SC,
    //            not cached) -- one in rx_control, the rest buffered,
    //            the last waiting for a link credit;
    //   phase 2: a WriteBackFull held for CompDBIDResp and a ReadClean
    //            held for its separate response; a snoop occupies
    //            rx_control, then the CompDBIDResp, the RespSepData and
    //            two more snoops arrive: RXRSP and RXSNP full at once.
    //            The ReadClean's DataSepResp follows.
    // Every snoop must get its own response (by TxnID), the write-back
    // its data, and the load its line, none lost or duplicated.  The
    // snoops are sent one at a time (the responder has one injection
    // slot): each as soon as the previous one is on RXSNP.  The buffer
    // occupancy is probed in the DUT; a phase that never fills its
    // buffer fails (the test would not test anything).
    int ut_rxsnp_occ, ut_rxrsp_occ, ut_rxsnp_occ_max, ut_rxrsp_occ_max;
    always @(posedge clk) begin
        automatic int ns = 0, nr = 0;
        for (int i = 0; i < `RNF_LCRD_RXSNP_MAX_VALUE; i++)
            ns += u_dut.rnf_cache.rx_control.rxsnp_valid_buf[i];
        for (int i = 0; i < `RNF_LCRD_RXRSP_MAX_VALUE; i++)
            nr += u_dut.rnf_cache.rx_control.rxrsp_valid_buf[i];
        ut_rxsnp_occ = ns;
        ut_rxrsp_occ = nr;
        if (ns > ut_rxsnp_occ_max) ut_rxsnp_occ_max = ns;
        if (nr > ut_rxrsp_occ_max) ut_rxrsp_occ_max = nr;
    end

    function automatic void ut_rbf_check_full(input string what, input int occ_max, input int size);
        if (occ_max < size)
            ut_fail($sformatf("%s buffer never full: at most %0d of %0d entries in use", what, occ_max, size));
        else
            ut_pass($sformatf("%s buffer full (%0d of %0d entries)", what, occ_max, size));
    endfunction

    // Send a snoop and wait until it is on RXSNP (link credit permitting).
    task automatic ut_rbf_snoop(input logic [4:0] op, input logic [11:0] txnid,
                                input logic [39:0] a, input logic rts = 1'b0);
        int unsigned c = 0;
        u_hnf.try_inject_snoop(op, txnid, {1'b0, a}, rts);
        while (!(rxsnpflitv && rxsnpflit[`CHIE_SNP_FLIT_TXNID_RANGE] === txnid) && c < 500) begin
            @(posedge clk); c++;
        end
        if (c >= 500) ut_fail($sformatf("snoop txnid=0x%03h not sent on RXSNP in 500 cycles", txnid));
    endtask

    // Evict the UD line `a`; its WriteBackFull is held (no CompDBIDResp).
    task automatic ut_rbf_held_wb(input logic [39:0] a, input logic [63:0] d, output ut_req_t wb);
        ut_install_ud(a, UT_LINE_A, d);
        for (int k = 0; k < `L15_WAY_COUNT; k++)
            ut_respond(UT_COMPDATA_SC, UT_LINE_B);   // the same-set loads
        ut_respond(UT_HOLD);                         // WriteBackFull: no CompDBIDResp yet
        do_set_conflict(a);
        ut_find_req(`CHIE_WRITEBACKFULL, a);
        wb = ut_last_req;
        repeat (20) @(posedge clk);
        ut_clear_queues();
    endtask

    task automatic ut_rbf_expect_snp(input logic [11:0] txnid, input bit data,
                                     input logic [2:0] resp, input logic [39:0] a,
                                     input logic [63:0] word);
        bit found;
        if (!data) begin
            ut_find_rsp(`CHIE_SNPRESP, txnid);
            if (ut_last_rsp.resp !== resp)
                ut_fail($sformatf("SnpResp txnid=0x%03h: Resp=%03b, expected %03b", txnid, ut_last_rsp.resp, resp));
            foreach (ut_dat_q[i]) if (ut_dat_q[i].txnid === txnid)
                ut_fail($sformatf("snoop txnid=0x%03h answered with both SnpResp and %s",
                                  txnid, ut_dat_name(ut_dat_q[i].opcode)));
            return;
        end
        ut_take_dat(txnid, found);
        if (!found) begin
            ut_fail($sformatf("no SnpRespData for snoop txnid=0x%03h", txnid));
            return;
        end
        if (ut_last_dat.opcode !== `CHIE_SNPRESPDATA || ut_last_dat.resp !== resp)
            ut_fail($sformatf("snoop txnid=0x%03h: got %s Resp=%03b, expected SnpRespData Resp=%03b",
                              txnid, ut_dat_name(ut_last_dat.opcode), ut_last_dat.resp, resp));
        else
            ut_pass($sformatf("SnpRespData txnid=0x%03h Resp=%03b", txnid, resp));
        expect_dat_word(a[5:0], word);
    endtask

    task automatic ut_t_rx_buffer_fill();
        logic [39:0] s0 = UT_BASE + 40'h1_7000, s1 = UT_BASE + 40'h1_7040,
                     s2 = UT_BASE + 40'h1_7080, s3 = UT_BASE + 40'h1_70c0,
                     w0 = UT_BASE + 40'h1_7100, r0 = UT_BASE + 40'h1_7140,
                     s4 = UT_BASE + 40'h1_7180, s5 = UT_BASE + 40'h1_71c0,
                     s6 = UT_BASE + 40'h1_7200;
        ut_req_t     wb0, rr;
        bit          found;
        int unsigned c = 0;
        ut_begin("rx_buffer_fill");
        ut_info($sformatf("RX buffers: RXSNP %0d, RXRSP %0d entries",
                          `RNF_LCRD_RXSNP_MAX_VALUE, `RNF_LCRD_RXRSP_MAX_VALUE));

        // ---- phase 1: RXSNP ----
        ut_info("--- phase 1: four snoops back to back ---");
        ut_install_ud(s0, UT_LINE_A, UT_DATA_1);
        ut_install_clean(s1, UT_LINE_A, 1'b0);
        ut_install_clean(s2, UT_LINE_B, 1'b0);
        repeat (50) @(posedge clk);
        ut_clear_queues();
        ut_rxsnp_occ_max = 0;
        ut_rbf_snoop(`CHIE_SNPUNIQUE, 12'h031, s0, 1'b0);
        ut_rbf_snoop(`CHIE_SNPSHARED, 12'h032, s1, 1'b1);
        ut_rbf_snoop(`CHIE_SNPUNIQUE, 12'h033, s2, 1'b0);
        ut_rbf_snoop(`CHIE_SNPUNIQUE, 12'h034, s3, 1'b0);
        ut_rbf_expect_snp(12'h031, 1'b1, `CHIE_SNP_RESP_I_PD, s0, UT_DATA_1);
        ut_rbf_expect_snp(12'h032, 1'b1, `CHIE_SNP_RESP_SC,   s1, ut_line_word(UT_LINE_A, s1));
        ut_rbf_expect_snp(12'h033, 1'b0, `CHIE_SNP_RESP_I,    s2, '0);
        ut_rbf_expect_snp(12'h034, 1'b0, `CHIE_SNP_RESP_I,    s3, '0);
        ut_rbf_check_full("RXSNP", ut_rxsnp_occ_max, `RNF_LCRD_RXSNP_MAX_VALUE);
        expect_quiet(100, "phase 1 snoops answered");
        // s1 stays SC: a load hits.
        expect_load(s1, ut_line_word(UT_LINE_A, s1));
        expect_quiet(50, "load hits the SC line");

        // ---- phase 2: RXRSP (and RXSNP) ----
        ut_info("--- phase 2: CompDBIDResp, RespSepData and two snoops behind a snoop ---");
        ut_rbf_held_wb(w0, UT_DATA_1, wb0);
        ut_install_clean(s4, UT_LINE_B, 1'b0);
        u_hnf.preload_line(r0, UT_LINE_B);
        repeat (50) @(posedge clk);
        ut_clear_queues();
        ut_respond(UT_HOLD);                         // ReadClean r0: answered by hand
        ut_ret_valid = 1'b0;
        fork
            do_load(r0);
        join_none
        expect_req(`CHIE_READCLEAN, r0, 1);
        rr = ut_last_req;
        repeat (20) @(posedge clk);
        ut_rxsnp_occ_max = 0;
        ut_rxrsp_occ_max = 0;
        ut_rbf_snoop(`CHIE_SNPUNIQUE, 12'h035, s4, 1'b0);
        while (!u_dut.rnf_cache.rx_control.rxsnp_valid_r && c < 100) begin @(posedge clk); c++; end
        if (!u_dut.rnf_cache.rx_control.rxsnp_valid_r)
            ut_fail("the first phase-2 snoop never reached rx_control");
        fork
            begin
                u_hnf.send_rsp_flit(u_hnf.build_comp(wb0.txnid, `CHIE_COMPDBIDRESP, 3'b000));
                u_hnf.send_rsp_flit(u_hnf.build_comp(rr.txnid, `CHIE_RESPSEPDATA, `CHIE_COMP_RESP_SC));
            end
            begin
                ut_rbf_snoop(`CHIE_SNPUNIQUE, 12'h036, s5, 1'b0);
                ut_rbf_snoop(`CHIE_SNPUNIQUE, 12'h037, s6, 1'b0);
            end
        join
        for (int k = 0; k < UT_BEATS; k++) begin
            automatic int off = 16 * ut_beat_dataid(k);
            u_hnf.send_dat_flit(u_hnf.build_compdata(rr.txnid, `CHIE_COMP_RESP_SC, 1'b0,
                                    UT_LINE_B[8*off +: CHIE_DATA_WIDTH_PARAM], ut_beat_dataid(k),
                                    `CHIE_DATASEPRESP, 2'b00, rr.addr[5:4]));
        end
        wait fork;
        // do_load returns on the first CPU-port message, which can come
        // before the load data: wait for the data itself.
        ut_wait_ret("load answered with RespSepData + DataSepResp");
        ut_check_ret(r0, ut_line_word(UT_LINE_B, r0), "load answered with RespSepData + DataSepResp");
        ut_find_rsp(`CHIE_COMPACK, rr.txnid);
        ut_rbf_expect_snp(12'h035, 1'b0, `CHIE_SNP_RESP_I, s4, '0);
        ut_rbf_expect_snp(12'h036, 1'b0, `CHIE_SNP_RESP_I, s5, '0);
        ut_rbf_expect_snp(12'h037, 1'b0, `CHIE_SNP_RESP_I, s6, '0);
        ut_take_dat(wb0.txnid, found);
        if (!found) ut_fail("no CopyBackWrData for the write-back");
        else begin
            ut_expect_field("CopyBackWrData Resp", ut_last_dat.resp, `CHIE_WRDATA_RESP_UD_PD);
            expect_dat_word(w0[5:0], UT_DATA_1);
            if (ut_last_line_be !== '1)
                ut_fail($sformatf("CopyBackWrData: byte enables 0x%016h, expected all", ut_last_line_be));
        end
        ut_rbf_check_full("RXRSP", ut_rxrsp_occ_max, `RNF_LCRD_RXRSP_MAX_VALUE);
        ut_rbf_check_full("RXSNP", ut_rxsnp_occ_max, `RNF_LCRD_RXSNP_MAX_VALUE);
        expect_quiet(100, "phase 2 done");
        ut_finish();
    endtask

    // ── wb_burst / wb_burst_full ────────────────────────────────────
    // Several WriteBackFulls outstanding at once.  `n` dirty lines, each
    // in its own L1.5 set, are evicted one after the other by same-set
    // loads; the HN-F holds every write-back (no CompDBIDResp), so the
    // RN-F issues them back to back while the earlier ones are still
    // outstanding.  Then:
    //   * every WriteBackFull must have a request-register entry when it
    //     is sent (else its CompDBIDResp finds nothing to match);
    //   * outstanding WriteBackFulls must have distinct TxnIDs (CHI);
    //   * the held ones are released at once, newest first;
    //   * each CopyBackWrData (found by TxnID) must carry its own line:
    //     Resp=UD_PD, all bytes, the stored word in the line image;
    //   * each line reloads with its stored word (responder memory).
    // wb_burst holds 4.  wb_burst_full evicts 8, more than the request
    // register holds (2*L15_NUM_THREADS+3 entries): once it is full the
    // RN-F must stall the next request (the evicting load or the
    // write-back).  The test plays a Home that is slow but not stuck:
    // after UT_WBB_FULL_WAIT cycles with the register full it completes
    // the oldest held write-back, and the burst must then go on.  In
    // wb_burst_full the register must fill at least once.
    localparam int UT_WBB_WAIT      = 3000;
    localparam int UT_WBB_FULL_WAIT = 200;

    localparam int UT_RREG_SIZE = `L15_NUM_THREADS*2+2+1;   // request_register.sv registersize
    function automatic int ut_rreg_occ();
        int n = 0;
        for (int i = 0; i < UT_RREG_SIZE; i++)
            n += u_dut.rnf_cache.rx_control.request_register.txreq_valid_r[i];
        return n;
    endfunction

    function automatic bit ut_rreg_has(input logic [11:0] txnid);
        for (int i = 0; i < UT_RREG_SIZE; i++)
            if (u_dut.rnf_cache.rx_control.request_register.txreq_valid_r[i] &&
                u_dut.rnf_cache.rx_control.request_register.txreq_txnid_r[i] === txnid)
                return 1'b1;
        return 1'b0;
    endfunction

    function automatic logic [63:0] ut_wbb_data(input int i);
        return UT_DATA_1 ^ {8{8'(8'h11 * (i + 1))}};
    endfunction

    // The CopyBackWrData of write-back `w` must carry its own line.
    task automatic ut_wbb_check_data(input ut_req_t w, input logic [63:0] d);
        bit found;
        ut_take_dat(w.txnid, found);
        if (!found) begin
            ut_fail($sformatf("no CopyBackWrData for the WriteBackFull to 0x%010h (txnid=0x%03h)",
                              w.addr, w.txnid));
            return;
        end
        if (ut_last_dat.opcode !== `CHIE_COPYBACKWRDATA || ut_last_dat.resp !== `CHIE_WRDATA_RESP_UD_PD)
            ut_fail($sformatf("write-back 0x%010h (txnid=0x%03h): got %s Resp=%03b, expected CopyBackWrData Resp=UD_PD",
                              w.addr, w.txnid, ut_dat_name(ut_last_dat.opcode), ut_last_dat.resp));
        ut_expect_line($sformatf("CopyBackWrData 0x%010h", w.addr), ut_line_put(UT_LINE_A, w.addr, d));
    endtask

    task automatic ut_wbb_run(input logic [39:0] base, input int n, input bit expect_full);
        automatic logic [39:0] a[] = new[n];
        automatic ut_req_t     wb[$];
        automatic int          wb_line[$];     // line index of wb[k]
        automatic bit          released[$];
        automatic int          n_early = 0;
        automatic int          max_out = 0;
        automatic bit          found;
        for (int i = 0; i < n; i++) a[i] = base + 40'(i) * 40'h40;

        ut_info($sformatf("--- %0d dirty lines from 0x%010h, write-backs held (request register %0d entries) ---",
                          n, base, UT_RREG_SIZE));
        for (int i = 0; i < n; i++)
            ut_install_ud(a[i], UT_LINE_A, ut_wbb_data(i));
        ut_clear_queues();

        // Evict one line at a time; each WriteBackFull stays outstanding.
        for (int i = 0; i < n; i++) begin
            automatic bit          loads_done = 1'b0;
            automatic int unsigned c = 0, full_c = 0;
            for (int k = 0; k < `L15_WAY_COUNT; k++)
                ut_respond(UT_COMPDATA_SC, UT_LINE_B);   // the same-set loads
            ut_respond(UT_HOLD);                         // WriteBackFull: no CompDBIDResp
            fork
                begin do_set_conflict(a[i]); loads_done = 1'b1; end
            join_none
            found = 1'b0;
            while (!(found && loads_done) && c < UT_WBB_WAIT) begin
                if (!found) begin
                    automatic int idx = -1;
                    foreach (ut_req_q[j])
                        if (idx < 0 && ut_req_q[j].opcode === `CHIE_WRITEBACKFULL &&
                            ut_line(ut_req_q[j].addr) === ut_line(a[i]))
                            idx = j;
                    if (idx >= 0) begin
                        automatic int out = 1;
                        foreach (released[k]) if (!released[k]) out++;
                        wb.push_back(ut_req_q[idx]);
                        wb_line.push_back(i);
                        released.push_back(1'b0);
                        ut_req_q.delete(idx);
                        found = 1'b1;
                        if (out > max_out) max_out = out;
                        ut_pass($sformatf("write-back %0d: WriteBackFull 0x%010h txnid=0x%03h (%0d outstanding, request register %0d/%0d)",
                                          i, a[i], wb[$].txnid, out, ut_rreg_occ(), UT_RREG_SIZE));
                        if (!ut_rreg_has(wb[$].txnid))
                            ut_fail($sformatf("write-back %0d: WriteBackFull txnid=0x%03h was sent but has no request-register entry (%0d/%0d in use) -- its CompDBIDResp cannot be matched",
                                              i, wb[$].txnid, ut_rreg_occ(), UT_RREG_SIZE));
                    end
                end
                // Register full for a while: the RN-F is stalled on it.
                // Complete the oldest held write-back to free an entry.
                full_c = (ut_rreg_occ() == UT_RREG_SIZE) ? full_c + 1 : 0;
                if (full_c >= UT_WBB_FULL_WAIT) begin
                    automatic int k = -1;
                    foreach (released[j]) if (k < 0 && !released[j]) k = j;
                    if (k < 0) begin
                        ut_fail($sformatf("request register full for %0d cycles with no write-back held", full_c));
                        ut_finish();
                    end
                    ut_pass($sformatf("register full for %0d cycles at eviction %0d, the RN-F waits: completing write-back 0x%010h (txnid=0x%03h)",
                                      full_c, i, wb[k].addr, wb[k].txnid));
                    u_hnf.send_rsp_flit(u_hnf.build_comp(wb[k].txnid, `CHIE_COMPDBIDRESP, 3'b000));
                    ut_wbb_check_data(wb[k], ut_wbb_data(wb_line[k]));
                    released[k] = 1'b1;
                    n_early++;
                    full_c = 0;
                    c = 0;
                end
                @(posedge clk); c++;
            end
            if (!found || !loads_done) begin
                ut_fail($sformatf("eviction %0d (0x%010h): %s within %0d cycles, request register %0d/%0d",
                                  i, a[i], !found ? "no WriteBackFull" : "the same-set loads did not complete",
                                  UT_WBB_WAIT, ut_rreg_occ(), UT_RREG_SIZE));
                ut_finish();
            end
            repeat (20) @(posedge clk);
            ut_clear_queues();                           // the same-set loads' traffic
        end

        if (expect_full) begin
            if (n_early == 0)
                ut_fail($sformatf("the request register never filled (at most %0d write-backs outstanding) -- the full case is not tested",
                                  max_out));
            else
                ut_pass($sformatf("register full %0d time(s); at most %0d write-backs outstanding",
                                  n_early, max_out));
        end

        // CHI: outstanding transactions need distinct TxnIDs.
        begin
            automatic bit dup = 1'b0;
            foreach (wb[i])
                for (int j = i + 1; j < wb.size(); j++)
                    if (!released[i] && !released[j] && wb[i].txnid === wb[j].txnid) begin
                        dup = 1'b1;
                        ut_fail($sformatf("WriteBackFull 0x%010h and 0x%010h are outstanding with the same TxnID 0x%03h",
                                          wb[i].addr, wb[j].addr, wb[i].txnid));
                    end
            if (!dup)
                ut_pass("outstanding WriteBackFulls: all TxnIDs distinct");
        end

        // Release the rest, newest first, then collect the data.  The
        // CompDBIDResps go out in the background: if the RN-F stops
        // taking RXRSP flits, the data checks below time out and fail.
        begin
            automatic int to_send = 0, n_sent = 0, n_chk = 0;
            foreach (released[k]) if (!released[k]) to_send++;
            fork
                for (int k = wb.size() - 1; k >= 0; k--)
                    if (!released[k]) begin
                        u_hnf.send_rsp_flit(u_hnf.build_comp(wb[k].txnid, `CHIE_COMPDBIDRESP, 3'b000));
                        n_sent++;
                    end
            join_none
            for (int k = wb.size() - 1; k >= 0; k--)
                if (!released[k]) begin
                    ut_wbb_check_data(wb[k], ut_wbb_data(wb_line[k]));
                    n_chk++;
                    if (n_sent < n_chk) begin
                        ut_fail($sformatf("the RN-F stopped taking CompDBIDResps: %0d of %0d sent",
                                          n_sent, to_send));
                        ut_finish();
                    end
                end
        end
        repeat (100) @(posedge clk);
        foreach (ut_dat_q[j])
            ut_fail($sformatf("extra DAT after the write-backs: %s txnid=0x%03h",
                              ut_dat_name(ut_dat_q[j].opcode), ut_dat_q[j].txnid));
        ut_clear_queues();

        // Memory now holds every line's own data.
        for (int i = 0; i < n; i++) begin
            ut_respond(UT_COMPDATA_SC, '0);
            expect_load(a[i], ut_wbb_data(i));
            expect_req(`CHIE_READCLEAN, a[i], 1);
            expect_compack(ut_last_req);
        end
        expect_quiet(100, "write-backs done");
    endtask

    task automatic ut_t_wb_burst();
        ut_begin("wb_burst");
        ut_wbb_run(UT_BASE + 40'h1_8000, 4, 1'b0);
        ut_finish();
    endtask

    task automatic ut_t_wb_burst_full();
        ut_begin("wb_burst_full");
        ut_wbb_run(UT_BASE + 40'h1_8400, 8, 1'b1);
        ut_finish();
    endtask

    // ── ifill ───────────────────────────────────────────────────────
    // Instruction fills (PCX IFILL).  Cacheable: ReadClean, the 32 B half
    // line returned to the core.  Non-cacheable: ReadNoSnp (8 B) answered
    // by hand with CompData, ReadReceipt + CompData in both orders, and
    // RespSepData + DataSepResp in both orders.  In the IO region the
    // ReadNoSnp is Device + ordered (Order=11): a later ordered request (an
    // NC store -> WriteNoSnpPtl) must wait for the ReadReceipt, and every
    // way of delivering the receipt (ReadReceipt early or late, RespSepData)
    // must unblock the next ordered request.
    localparam logic [39:0] UT_IO_BASE   = 40'hFF_F100_0000; // IO_REGION_BASE (rnf_param.v)
    localparam logic [39:0] UT_IO_SIZE   = 40'h00_0000_1000; // IO_REGION_SIZE
    localparam logic [39:0] UT_BOOT_BASE = 40'hFF_F101_0000; // BOOT_REGION_BASE
    localparam logic [39:0] UT_BOOT_SIZE = 40'h00_0001_0000; // BOOT_REGION_SIZE
    localparam int unsigned UT_IF_GAP  = 40;                 // cycles between the two halves of a response

    typedef enum int {UT_RNS_COMPDATA, UT_RNS_RECEIPT_FIRST, UT_RNS_RECEIPT_LAST,
                      UT_RNS_SEP_RSP_FIRST, UT_RNS_SEP_DAT_FIRST} ut_rns_mode_e;

    // The one DAT beat of an 8 B ReadNoSnp: the beat holding r.addr.
    task automatic ut_rns_send_data(input ut_req_t r, input logic [511:0] img, input bit sep);
        automatic int off = (int'(r.addr[5:0]) / UT_BEAT_BYTES) * UT_BEAT_BYTES;
        u_hnf.send_dat_flit(u_hnf.build_compdata(r.txnid, `CHIE_COMP_RESP_UC, 1'b0,
                                                 img[8*off +: CHIE_DATA_WIDTH_PARAM], 2'(off / 16),
                                                 sep ? `CHIE_DATASEPRESP : `CHIE_COMPDATA,
                                                 2'b00, r.addr[5:4]));
    endtask

    task automatic ut_rns_respond(input ut_req_t r, input logic [511:0] img, input ut_rns_mode_e mode);
        case (mode)
            UT_RNS_COMPDATA:
                ut_rns_send_data(r, img, 1'b0);
            UT_RNS_RECEIPT_FIRST: begin
                u_hnf.send_rsp_flit(u_hnf.build_comp(r.txnid, `CHIE_READRECEIPT, 3'b000));
                repeat (UT_IF_GAP) @(posedge clk);
                ut_rns_send_data(r, img, 1'b0);
            end
            UT_RNS_RECEIPT_LAST: begin
                ut_rns_send_data(r, img, 1'b0);
                repeat (UT_IF_GAP) @(posedge clk);
                u_hnf.send_rsp_flit(u_hnf.build_comp(r.txnid, `CHIE_READRECEIPT, 3'b000));
            end
            UT_RNS_SEP_RSP_FIRST: begin
                u_hnf.send_rsp_flit(u_hnf.build_comp(r.txnid, `CHIE_RESPSEPDATA, `CHIE_COMP_RESP_UC));
                repeat (UT_IF_GAP) @(posedge clk);
                ut_rns_send_data(r, img, 1'b1);
            end
            UT_RNS_SEP_DAT_FIRST: begin
                ut_rns_send_data(r, img, 1'b1);
                repeat (UT_IF_GAP) @(posedge clk);
                u_hnf.send_rsp_flit(u_hnf.build_comp(r.txnid, `CHIE_RESPSEPDATA, `CHIE_COMP_RESP_UC));
            end
        endcase
    endtask

    function automatic void ut_check_req_attr(input string what, input ut_req_t r,
                                              input logic [1:0] order, input logic [3:0] memattr,
                                              input logic [2:0] size,  input logic snpattr);
        ut_expect_field({what, " Order"},   r.order,   order);
        ut_expect_field({what, " MemAttr"}, r.memattr, memattr);
        ut_expect_field({what, " Size"},    r.size,    size);
        ut_expect_field({what, " SnpAttr"}, r.snpattr, snpattr);
    endfunction

    task automatic ut_wait_ret(input string what);
        int unsigned c = 0;
        while (!ut_ret_valid && c < UT_TIMEOUT) begin @(posedge clk); c++; end
        if (!ut_ret_valid) ut_fail($sformatf("%s: nothing returned to the core", what));
    endtask

    // A cacheable IFILL returns the 32 B half of the line holding `addr`.
    function automatic void ut_check_ifill_ret(input logic [39:0] addr, input logic [511:0] img);
        logic [255:0] exp = img[256*addr[5] +: 256];
        if (!ut_ret_valid) return;
        if (ut_ret_type !== `CPX_RESTYPE_IFILL1)
            ut_fail($sformatf("ifill 0x%010h: return type %0h, expected IFILL", addr, ut_ret_type));
        else if (ut_ret_data[255:0] !== exp)
            ut_fail($sformatf("ifill 0x%010h: expected 0x%064h, got 0x%064h", addr, exp, ut_ret_data[255:0]));
        else
            ut_pass($sformatf("ifill 0x%010h returned its 32 B half line", addr));
    endfunction

    // NC IFILL -> ReadNoSnp, answered by hand in `mode`.
    task automatic ut_ifill_nc_case(input logic [39:0] a, input logic [511:0] img,
                                    input ut_rns_mode_e mode, input bit ordered);
        ut_req_t r;
        ut_info($sformatf("--- NC ifill 0x%010h (%s), %s ---", a,
                          ordered ? "IO, ordered" : "unordered", mode.name()));
        ut_respond(UT_HOLD);
        ut_ret_valid = 1'b0;
        fork do_ifill(a, 1'b1); join_none
        expect_req(`CHIE_READNOSNP, a, 1);
        r = ut_last_req;
        ut_check_req_attr("ReadNoSnp", r, ordered ? 2'b11 : 2'b00,
                          {2'b00, ordered, 1'b0}, `CHIE_SIZE8B, 1'b0);
        ut_expect_field("ReadNoSnp address", r.addr[11:0], a[11:0]);
        ut_rns_respond(r, img, mode);
        expect_compack(r);
        ut_wait_ret("NC ifill");
        ut_check_ret(a, ut_line_word(img, a), "NC ifill", 1'b1);
        repeat (20) @(posedge clk);
    endtask

    // An ordered request must still be issued: the previous ordered
    // request's receipt was taken.
    task automatic ut_ifill_ordered_probe(input logic [39:0] w, input string after);
        ut_info($sformatf("--- ordered WriteNoSnpPtl after %s ---", after));
        ut_respond(UT_DBIDRESP_COMP);
        do_store_nc(w, UT_DATA_2);
        expect_req(`CHIE_WRITENOSNPPTL, w);
        ut_expect_field("WriteNoSnpPtl Order", ut_last_req.order, 2'b11);
        expect_dat(`CHIE_NONCOPYBACKWRDATA, -1, ut_last_req.txnid, 1'b0);
        ut_check_partial_write(w[5:0], UT_DATA_2, "WriteNoSnpPtl data");
        expect_compack(ut_last_req);
        repeat (20) @(posedge clk);
    endtask

    // Ordered ReadNoSnp held without a receipt: an ordered WriteNoSnpPtl
    // behind it must not be issued until the ReadReceipt arrives.
    task automatic ut_ifill_ordered_gate(input logic [39:0] a, input logic [39:0] w,
                                         input logic [511:0] img);
        ut_req_t r, wr;
        ut_info("--- ordered ReadNoSnp blocks an ordered WriteNoSnpPtl until ReadReceipt ---");
        ut_respond(UT_HOLD);              // ReadNoSnp
        ut_respond(UT_DBIDRESP_COMP);     // WriteNoSnpPtl
        ut_ret_valid = 1'b0;
        fork do_ifill(a, 1'b1); join_none
        expect_req(`CHIE_READNOSNP, a, 1);
        r = ut_last_req;
        ut_expect_field("ReadNoSnp Order", r.order, 2'b11);
        fork do_store_nc(w, UT_DATA_1); join_none
        repeat (300) @(posedge clk);
        if (ut_req_q.size() != 0)
            ut_fail($sformatf("%s to 0x%010h issued before the ReadReceipt of the ordered ReadNoSnp",
                              ut_req_name(ut_req_q[0].opcode), ut_req_q[0].addr));
        else
            ut_pass("ordered WriteNoSnpPtl held while the ReadNoSnp has no receipt");
        u_hnf.send_rsp_flit(u_hnf.build_comp(r.txnid, `CHIE_READRECEIPT, 3'b000));
        expect_req(`CHIE_WRITENOSNPPTL, w);
        wr = ut_last_req;
        ut_expect_field("WriteNoSnpPtl Order", wr.order, 2'b11);
        expect_dat(`CHIE_NONCOPYBACKWRDATA, -1, wr.txnid, 1'b0);
        ut_check_partial_write(w[5:0], UT_DATA_1, "WriteNoSnpPtl data");
        expect_compack(wr);
        repeat (UT_IF_GAP) @(posedge clk);
        ut_rns_send_data(r, img, 1'b0);
        expect_compack(r);
        ut_wait_ret("NC ifill");
        ut_check_ret(a, ut_line_word(img, a), "NC ifill", 1'b1);
        repeat (20) @(posedge clk);
    endtask

    // Cacheable IFILL -> ReadClean; the requested 32 B half comes back.
    task automatic ut_ifill_cached(input logic [39:0] a);
        ut_info($sformatf("--- cacheable ifill 0x%010h ---", a));
        ut_respond(UT_COMPDATA_SC);
        ut_ret_valid = 1'b0;
        do_ifill(a, 1'b0);
        expect_req(`CHIE_READCLEAN, a, 1);
        ut_check_req_attr("ReadClean (ifill)", ut_last_req, 2'b00, 4'b0101, `CHIE_SIZE64B, 1'b1);
        expect_compack(ut_last_req);
        ut_wait_ret("cacheable ifill");
        ut_check_ifill_ret(a, UT_LINE_A);
        repeat (20) @(posedge clk);
    endtask

    task automatic ut_t_ifill();
        logic [39:0] c  = UT_BASE + 40'h1_c000;     // cacheable fills
        logic [39:0] n  = UT_BASE + 40'h1_c100;     // NC, outside the IO region: unordered
        logic [39:0] io = UT_IO_BASE;               // NC in the IO region: ordered
        ut_begin("ifill");
        // Cacheable: both halves of one line, then a second line.
        u_hnf.preload_line(c,          UT_LINE_A);
        u_hnf.preload_line(c + 40'h40, UT_LINE_A);
        ut_ifill_cached(c);
        ut_ifill_cached(c + 40'h20);
        ut_ifill_cached(c + 40'h40 + 40'h20);
        // Non-cacheable, unordered.
        ut_ifill_nc_case(n + 40'h008, UT_LINE_B, UT_RNS_COMPDATA,      1'b0);
        ut_ifill_nc_case(n + 40'h070, UT_LINE_B, UT_RNS_SEP_RSP_FIRST, 1'b0);
        ut_ifill_nc_case(n + 40'h0a8, UT_LINE_B, UT_RNS_SEP_DAT_FIRST, 1'b0);
        // Non-cacheable in the IO region, ordered.
        ut_ifill_ordered_gate(io + 40'h010, io + 40'h808, UT_LINE_A);
        ut_ifill_nc_case(io + 40'h058, UT_LINE_A, UT_RNS_RECEIPT_FIRST, 1'b1);
        ut_ifill_ordered_probe(io + 40'h848, "ReadReceipt before CompData");
        ut_ifill_nc_case(io + 40'h0c8, UT_LINE_B, UT_RNS_SEP_RSP_FIRST, 1'b1);
        ut_ifill_ordered_probe(io + 40'h8c8, "RespSepData before DataSepResp");
        ut_ifill_nc_case(io + 40'h138, UT_LINE_B, UT_RNS_SEP_DAT_FIRST, 1'b1);
        ut_ifill_ordered_probe(io + 40'h908, "DataSepResp before RespSepData");
        // Last: a ReadReceipt arriving after CompData + CompAck have retired
        // the request.  If the RN-F mishandles it, nothing after it works.
        ut_ifill_nc_case(io + 40'h0b0, UT_LINE_A, UT_RNS_RECEIPT_LAST,  1'b1);
        ut_ifill_ordered_probe(io + 40'h888, "ReadReceipt after CompData");
        // Region bounds of the Device decision (txreq_encoder): the boot
        // ROM region is Device too; the gap between the IO and boot
        // regions and the space just above the boot region are Normal.
        ut_ifill_nc_case(UT_BOOT_BASE + 40'h018, UT_LINE_A, UT_RNS_RECEIPT_FIRST, 1'b1);
        ut_ifill_ordered_probe(io + 40'h948, "ReadNoSnp from the boot region");
        ut_ifill_nc_case(UT_BOOT_BASE + UT_BOOT_SIZE - 40'h8, UT_LINE_B, UT_RNS_RECEIPT_FIRST, 1'b1);
        ut_ifill_nc_case(UT_IO_BASE + UT_IO_SIZE + 40'h020, UT_LINE_B, UT_RNS_COMPDATA, 1'b0);
        ut_ifill_nc_case(UT_BOOT_BASE - 40'h8,              UT_LINE_A, UT_RNS_COMPDATA, 1'b0);
        ut_ifill_nc_case(UT_BOOT_BASE + UT_BOOT_SIZE + 40'h028, UT_LINE_A, UT_RNS_COMPDATA, 1'b0);
        expect_quiet(100, "all instruction fills done");
        ut_finish();
    endtask

    // ── LR / SC ─────────────────────────────────────────────────────
    // RISC-V LR/SC as this RN-F implements it (no CHI exclusives):
    //   LR  = PCX AMO_OP_LR: the L1.5 drops its own copy of the line
    //         (WriteBackFull first if dirty), sends ReadUnique and fills
    //         the line in M with the reservation flag set for the LR's
    //         16 B sub-block (rnf_pipeline ACKDT_LR).  The old value is
    //         returned to the core.
    //   SC  = PCX AMO_OP_SC, no CHI traffic: writes the L1.5 only if the
    //         line is in M with the flag set for the SC's sub-block; the
    //         result word at the CPU port is 0 on success and
    //         0x0000_0001_0000_0001 on failure (4 B SC; rnf_pipeline
    //         L15_CPX_SOURCE_LRSC_FLAG).  Every SC clears the flag, pass or
    //         fail.
    //   The reservation is lost when the line is snooped (invalidated or
    //   downgraded), evicted, flushed, or walked by another atomic or an
    //   NC access to the line.
    // RISC-V (Unprivileged ISA, "A" extension): an SC must fail if the
    // address is not in the reservation set of the most recent LR, and
    // every SC, successful or not, invalidates the reservation.
    localparam logic [63:0] UT_SC_FAIL    = 64'h0000_0001_0000_0001;    // 4 B SC
    localparam logic [63:0] UT_SC_FAIL_8B = 64'h0000_0000_0000_0001;    // 8 B SC
    localparam logic [63:0] UT_SC_DATA = 64'h5C5C_0001_5C5C_0001;

    // 4 B SC of `d` into the 8 B word `old` (8 B aligned address).
    function automatic logic [63:0] ut_sc_word(input logic [63:0] old, input logic [63:0] d);
        return {old[63:32], d[31:0]};
    endfunction

    // LR to a line not in the cache: ReadUnique, answered with `kind`
    // (CompData_UC or CompData_UD_PD) from `img`.
    task automatic ut_lr(input logic [39:0] a, input logic [511:0] img, input string what,
                         input ut_resp_kind_e kind = UT_COMPDATA_UC,
                         input logic [2:0]    size = `MSG_DATA_SIZE_4B);
        ut_info($sformatf("--- LR 0x%010h (%s) ---", a, what));
        ut_respond(kind, img);
        ut_ret_valid = 1'b0;
        do_amo(a, `L15_AMO_OP_LR, 64'h0, 1'b1, size);
        expect_req(`CHIE_READUNIQUE, a, 1);
        expect_compack(ut_last_req);
        ut_wait_ret("LR");
        ut_check_ret(a, ut_line_word(img, a), "LR");
        repeat (10) @(posedge clk);
    endtask

    // LR to a line the L1.5 holds in M: WriteBackFull with the line (word
    // `w` at `a`) first, then ReadUnique, served from the written-back
    // memory; the LR returns `w`.
    task automatic ut_lr_dirty(input logic [39:0] a, input logic [63:0] w, input string what);
        ut_info($sformatf("--- LR 0x%010h (%s: line in M, WriteBackFull first) ---", a, what));
        ut_respond(UT_COMPDBIDRESP);
        ut_respond(UT_COMPDATA_UC);
        ut_ret_valid = 1'b0;
        do_amo(a, `L15_AMO_OP_LR, 64'h0);
        expect_req(`CHIE_WRITEBACKFULL, a);
        expect_dat(`CHIE_COPYBACKWRDATA, `CHIE_COMP_RESP_UD_PD, ut_last_req.txnid);
        expect_dat_word(a[5:0], w);
        expect_req(`CHIE_READUNIQUE, a, 1);
        expect_compack(ut_last_req);
        ut_wait_ret("LR");
        ut_check_ret(a, w, $sformatf("LR (%s)", what));
        repeat (10) @(posedge clk);
    endtask

    // SC of `d` to `a`; expect success (ok=1) or failure, and no CHI traffic.
    task automatic ut_sc(input logic [39:0] a, input logic [63:0] d, input bit ok, input string what,
                         input logic [2:0] size = `MSG_DATA_SIZE_4B);
        logic [63:0] got;
        logic [63:0] fail = (size == `MSG_DATA_SIZE_8B) ? UT_SC_FAIL_8B : UT_SC_FAIL;
        ut_info($sformatf("--- SC 0x%010h (%s): expect %s ---", a, what, ok ? "success" : "failure"));
        ut_ret_valid = 1'b0;
        do_amo(a, `L15_AMO_OP_SC, d, 1'b1, size);
        ut_wait_ret("SC");
        if (!ut_ret_valid) return;
        if (ut_ret_type !== `CPX_RESTYPE_ATOMIC_RES)
            ut_fail($sformatf("SC 0x%010h: return type 0x%h, expected ATOMIC_RES", a, ut_ret_type));
        got = l15_ret_word(ut_ret_data, a, 1'b1);
        if (got === (ok ? 64'h0 : fail))
            ut_pass($sformatf("SC 0x%010h %s (%s)", a, ok ? "succeeded" : "failed", what));
        else
            ut_fail($sformatf("SC 0x%010h (%s): result 0x%016h, expected %s (0x%016h)", a, what, got,
                              ok ? "success" : "failure", ok ? 64'h0 : fail));
        expect_quiet(30, "an SC sends no CHI request");
    endtask

    task automatic ut_t_lrsc();
        logic [39:0] b = UT_BASE + 40'h2_8000;      // one line per case, all in different sets
        logic [39:0] a;
        logic [63:0] w;
        ut_req_t     r;
        ut_begin("lrsc");

        // 1. LR, SC: success; the SC data is in the line; a second SC
        //    fails (the first one used up the reservation); the dirty
        //    line goes out with the SC data when snooped.
        a = b + 40'h000;
        ut_lr(a, UT_LINE_A, "pass");
        ut_sc(a, UT_SC_DATA, 1'b1, "after LR");
        w = ut_sc_word(ut_line_word(UT_LINE_A, a), UT_SC_DATA);
        expect_load(a, w);
        ut_sc(a, UT_DATA_1, 1'b0, "second SC after a successful one");
        expect_load(a, w);
        ut_snoop(`CHIE_SNPUNIQUE, a);
        expect_dat(`CHIE_SNPRESPDATA, `CHIE_SNP_RESP_I_PD, UT_SNP_TXNID);
        expect_dat_word(a[5:0], w);
        repeat (30) @(posedge clk);

        // 2. SC with no LR, line not cached: fails, memory untouched.
        a = b + 40'h040;
        u_hnf.preload_line(a, UT_LINE_B);
        ut_sc(a, UT_SC_DATA, 1'b0, "no LR, line not cached");
        ut_respond(UT_COMPDATA_SC, '0);
        expect_load(a, ut_line_word(UT_LINE_B, a));
        expect_req(`CHIE_READCLEAN, a, 1);
        expect_compack(ut_last_req);

        // 3. SC with no LR to a line held dirty (store): fails, the line
        //    keeps the store data.
        a = b + 40'h080;
        ut_install_ud(a, UT_LINE_A, UT_DATA_1);
        ut_sc(a, UT_SC_DATA, 1'b0, "no LR, line in M");
        expect_load(a, UT_DATA_1);

        // 4. LR, SC to another word of the same 16 B sub-block: success.
        a = b + 40'h0C0;
        ut_lr(a, UT_LINE_B, "SC to the other word of the sub-block");
        ut_sc(a + 40'h8, UT_SC_DATA, 1'b1, "same 16 B sub-block, other word");
        expect_load(a + 40'h8, ut_sc_word(ut_line_word(UT_LINE_B, a + 40'h8), UT_SC_DATA));

        // 5. LR, SC to another sub-block of the line: fails, and that
        //    failed SC ends the reservation, so an SC to the LR address
        //    fails too.
        a = b + 40'h100;
        ut_lr(a, UT_LINE_A, "SC outside the reserved sub-block");
        ut_sc(a + 40'h20, UT_SC_DATA, 1'b0, "other 16 B sub-block");
        ut_sc(a, UT_SC_DATA, 1'b0, "after a failed SC");
        expect_load(a, ut_line_word(UT_LINE_A, a));
        expect_load(a + 40'h20, ut_line_word(UT_LINE_A, a + 40'h20));

        // 6. LR, load hits to the line, SC: success.
        a = b + 40'h140;
        ut_lr(a, UT_LINE_B, "loads in between");
        expect_load(a, ut_line_word(UT_LINE_B, a));
        expect_load(a + 40'h30, ut_line_word(UT_LINE_B, a + 40'h30));
        ut_sc(a, UT_SC_DATA, 1'b1, "after loads to the line");

        // 7. LR, own store to another word of the line, SC: success
        //    (RISC-V lets a same-hart store keep the reservation; this
        //    RN-F does), both writes in the line.
        a = b + 40'h180;
        ut_lr(a, UT_LINE_A, "own store in between");
        do_store(a + 40'h28, UT_DATA_2);
        expect_quiet(30, "store hit in M");
        ut_sc(a, UT_SC_DATA, 1'b1, "after an own store to the line");
        expect_load(a, ut_sc_word(ut_line_word(UT_LINE_A, a), UT_SC_DATA));
        expect_load(a + 40'h28, UT_DATA_2);

        // 8. LR, SnpUnique (another hart's store): the line goes, the SC fails.
        a = b + 40'h1C0;
        ut_lr(a, UT_LINE_B, "SnpUnique in between");
        ut_snoop(`CHIE_SNPUNIQUE, a);
        expect_dat(`CHIE_SNPRESPDATA, `CHIE_SNP_RESP_I_PD, UT_SNP_TXNID);
        repeat (30) @(posedge clk);
        ut_sc(a, UT_SC_DATA, 1'b0, "after SnpUnique");

        // 9. LR, SnpCleanInvalid: the SC fails.
        a = b + 40'h200;
        ut_lr(a, UT_LINE_A, "SnpCleanInvalid in between");
        ut_snoop(`CHIE_SNPCLEANINVALID, a);
        expect_dat(`CHIE_SNPRESPDATA, `CHIE_SNP_RESP_I_PD, UT_SNP_TXNID);
        repeat (30) @(posedge clk);
        ut_sc(a, UT_SC_DATA, 1'b0, "after SnpCleanInvalid");

        // 10. LR, SnpShared (another hart's read): the line is downgraded
        //     to SC, the SC fails and does not write the line.
        a = b + 40'h240;
        ut_lr(a, UT_LINE_B, "SnpShared in between");
        ut_snoop(`CHIE_SNPSHARED, a);
        expect_dat(`CHIE_SNPRESPDATA, `CHIE_SNP_RESP_SC_PD, UT_SNP_TXNID);
        repeat (30) @(posedge clk);
        ut_sc(a, UT_SC_DATA, 1'b0, "after SnpShared");
        expect_load(a, ut_line_word(UT_LINE_B, a));

        // 11. LR, another atomic to the same line: the atomic's walk drops
        //     the line, the SC fails.
        a = b + 40'h280;
        ut_lr(a, UT_LINE_A, "AMO to the line in between");
        ut_respond(UT_COMPDBIDRESP);                    // the walk writes the M line back
        ut_respond(UT_DBIDRESP_COMPDATA, UT_LINE_A);
        ut_ret_valid = 1'b0;
        do_amo(a + 40'h10, `L15_AMO_OP_ADD, UT_AMO_OPERAND);
        expect_req(`CHIE_WRITEBACKFULL, a);
        expect_req(`CHIE_ATOMICLOAD_ADD, a + 40'h10, 1);
        repeat (50) @(posedge clk);
        ut_clear_queues();
        ut_sc(a, UT_SC_DATA, 1'b0, "after an AMO to the line");

        // 12. LR, an atomic to another line: the reservation stays.
        a = b + 40'h2C0;
        ut_lr(a, UT_LINE_B, "AMO to another line in between");
        ut_atomic(b + 40'h3C0, `L15_AMO_OP_ADD, `CHIE_ATOMICLOAD_ADD);
        ut_sc(a, UT_SC_DATA, 1'b1, "after an AMO to another line");

        // 13. LR, NC store to the line: its walk drops the line, the SC fails.
        a = b + 40'h300;
        ut_lr(a, UT_LINE_A, "NC store to the line in between");
        ut_respond(UT_COMPDBIDRESP);                    // the walk writes the M line back
        ut_respond(UT_DBIDRESP_COMP);
        do_store_nc(a + 40'h30, UT_DATA_2);
        expect_req(`CHIE_WRITEBACKFULL, a);
        expect_dat(`CHIE_COPYBACKWRDATA, `CHIE_COMP_RESP_UD_PD, ut_last_req.txnid);
        expect_req(`CHIE_WRITENOSNPPTL, a + 40'h30);
        expect_dat(`CHIE_NONCOPYBACKWRDATA, -1, ut_last_req.txnid, 1'b0);
        ut_check_partial_write(6'h30, UT_DATA_2, "WriteNoSnpPtl data");
        expect_compack(ut_last_req);
        repeat (20) @(posedge clk);
        ut_sc(a, UT_SC_DATA, 1'b0, "after an NC store to the line");

        // 14. LR, the line evicted by same-set fills: the SC fails.
        a = b + 40'h340;
        ut_lr(a, UT_LINE_B, "eviction in between");
        do_set_conflict(a);
        ut_find_req(`CHIE_WRITEBACKFULL, a);
        repeat (100) @(posedge clk);
        ut_clear_queues();              // the same-set loads' traffic
        ut_sc(a, UT_SC_DATA, 1'b0, "after the line was evicted");

        // 15. LR to a line held dirty: written back first, then ReadUnique;
        //     the LR returns the dirty data, the SC succeeds.
        a = b + 40'h380;
        ut_install_ud(a, UT_LINE_A, UT_DATA_1);
        ut_lr_dirty(a, UT_DATA_1, "line dirty from a store");
        ut_sc(a, UT_SC_DATA, 1'b1, "after LR of a dirty line");

        // 16. LR a, LR c, SC a: the most recent LR reserved c, so the SC
        //     to a must fail (RISC-V), and leave a unchanged.
        a = b + 40'h400;
        ut_lr(a, UT_LINE_A, "first of two LRs");
        ut_lr(b + 40'h440, UT_LINE_B, "second LR, other line");
        ut_sc(a, UT_SC_DATA, 1'b0, "to the first LR's line after a second LR");
        expect_load(a, ut_line_word(UT_LINE_A, a));
        //     The SC to a cleared only a's flag: the SC to c (the most
        //     recent LR) still passes.
        ut_sc(b + 40'h440, UT_SC_DATA, 1'b1, "to the second LR's line");
        expect_load(b + 40'h440, ut_sc_word(ut_line_word(UT_LINE_B, b + 40'h440), UT_SC_DATA));

        // 17. SnpUnique while the LR's ReadUnique waits for its data: the
        //     RN-F has no copy (SnpResp_I); the CompData that follows sets
        //     the reservation, so the SC succeeds.
        a = b + 40'h480;
        ut_info($sformatf("--- LR 0x%010h, SnpUnique before its CompData ---", a));
        ut_respond(UT_HOLD);
        ut_ret_valid = 1'b0;
        fork
            do_amo(a, `L15_AMO_OP_LR, 64'h0);
        join_none
        expect_req(`CHIE_READUNIQUE, a, 1);
        r = ut_last_req;
        repeat (10) @(posedge clk);
        ut_snoop(`CHIE_SNPUNIQUE, a);
        expect_rsp(`CHIE_SNPRESP, `CHIE_SNP_RESP_I, UT_SNP_TXNID);
        for (int k = 0; k < UT_BEATS; k++)
            ut_send_beat(r, `CHIE_COMP_RESP_UC, UT_LINE_B, ut_beat_dataid(k));
        wait fork;
        expect_compack(r);
        ut_wait_ret("LR");
        ut_check_ret(a, ut_line_word(UT_LINE_B, a), "LR with a snoop before its data");
        repeat (10) @(posedge clk);
        ut_sc(a, UT_SC_DATA, 1'b1, "LR's ReadUnique crossed a SnpUnique");

        // 18. LR, cbo.flush of the line: written back, the SC fails.
        a = b + 40'h4C0;
        ut_lr(a, UT_LINE_A, "cbo.flush in between");
        ut_respond(UT_COMPDBIDRESP);
        do_cbo_flush(a);
        expect_req(`CHIE_WRITEBACKFULL, a);
        expect_dat(`CHIE_COPYBACKWRDATA, `CHIE_COMP_RESP_UD_PD, ut_last_req.txnid);
        expect_dat_word(a[5:0], ut_line_word(UT_LINE_A, a));
        ut_sc(a, UT_SC_DATA, 1'b0, "after cbo.flush");

        // 19. LR answered with CompData_UD_PD (dirty data handed over):
        //     the SC succeeds and the snooped line carries the SC data.
        a = b + 40'h500;
        ut_lr(a, UT_LINE_A, "answered with CompData_UD_PD", UT_COMPDATA_UD_PD);
        ut_sc(a, UT_SC_DATA, 1'b1, "after an LR filled UD_PD");
        ut_snoop(`CHIE_SNPUNIQUE, a);
        expect_dat(`CHIE_SNPRESPDATA, `CHIE_SNP_RESP_I_PD, UT_SNP_TXNID);
        expect_dat_word(a[5:0], ut_sc_word(ut_line_word(UT_LINE_A, a), UT_SC_DATA));
        repeat (30) @(posedge clk);

        // 20. LR, LR again to the same line, SC: the second LR writes the
        //     M line back, refetches it and reserves it again: success.
        //     A further LR/SC pair to the line then returns and keeps the
        //     first SC's data.
        a = b + 40'h540;
        ut_lr(a, UT_LINE_B, "first of two LRs to one line");
        ut_lr_dirty(a, ut_line_word(UT_LINE_B, a), "repeated LR");
        ut_sc(a, UT_SC_DATA, 1'b1, "after a repeated LR");
        w = ut_sc_word(ut_line_word(UT_LINE_B, a), UT_SC_DATA);
        ut_lr_dirty(a, w, "LR after a successful SC");
        ut_sc(a, UT_DATA_1, 1'b1, "second LR/SC pair");
        expect_load(a, ut_sc_word(w, UT_DATA_1));

        // 21. LR, SC (success), the line evicted: the WriteBackFull
        //     carries the SC data, and a reload returns it.
        a = b + 40'h580;
        ut_lr(a, UT_LINE_A, "SC, then eviction");
        ut_sc(a, UT_SC_DATA, 1'b1, "before the eviction");
        w = ut_sc_word(ut_line_word(UT_LINE_A, a), UT_SC_DATA);
        do_set_conflict(a);
        ut_find_req(`CHIE_WRITEBACKFULL, a);
        ut_skip_dat_until(ut_last_req.txnid);
        expect_dat(`CHIE_COPYBACKWRDATA, `CHIE_COMP_RESP_UD_PD, ut_last_req.txnid);
        expect_dat_word(a[5:0], w);
        repeat (100) @(posedge clk);
        ut_clear_queues();              // the same-set loads' traffic
        expect_load(a, w);
        repeat (50) @(posedge clk);
        ut_clear_queues();              // the reload's ReadClean

        // 22. 8 B LR / SC: the SC writes the whole word; a second SC fails
        //     with the 8 B failure code.
        a = b + 40'h5C0;
        ut_lr(a, UT_LINE_B, "8 B", UT_COMPDATA_UC, `MSG_DATA_SIZE_8B);
        ut_sc(a, UT_DATA_2, 1'b1, "8 B", `MSG_DATA_SIZE_8B);
        expect_load(a, UT_DATA_2);
        ut_sc(a, UT_DATA_1, 1'b0, "8 B, after a successful SC", `MSG_DATA_SIZE_8B);
        expect_load(a, UT_DATA_2);

        // 23. LR, instruction fetch from the line: the L1.5 does not serve
        //     ifills from its data array, so a ReadClean goes out although
        //     the line is held UD (CHI-E Table 4-4 permits that); the
        //     returned data is not installed, the line stays M with its
        //     reservation, and the SC succeeds.
        a = b + 40'h600;
        ut_lr(a, UT_LINE_A, "ifill in between");
        ut_respond(UT_COMPDATA_SC, UT_LINE_A);
        ut_ret_valid = 1'b0;
        do_ifill(a, 1'b0);
        expect_req(`CHIE_READCLEAN, a, 1);
        expect_compack(ut_last_req);
        ut_wait_ret("ifill");
        ut_check_ifill_ret(a, UT_LINE_A);
        repeat (20) @(posedge clk);
        ut_sc(a, UT_SC_DATA, 1'b1, "after an ifill of the line");
        expect_load(a, ut_sc_word(ut_line_word(UT_LINE_A, a), UT_SC_DATA));

`ifdef RNF_TB_HAS_READNOSNP
        // 24. LR, NC load from the line: its walk writes the M line back
        //     and drops it, then ReadNoSnp; the SC fails.
        a = b + 40'h640;
        ut_lr(a, UT_LINE_B, "NC load in between");
        ut_respond(UT_COMPDBIDRESP);
        ut_respond(UT_COMPDATA_UC);
        ut_ret_valid = 1'b0;
        do_load_nc(a + 40'h8);
        expect_req(`CHIE_WRITEBACKFULL, a);
        expect_dat(`CHIE_COPYBACKWRDATA, `CHIE_COMP_RESP_UD_PD, ut_last_req.txnid);
        expect_req(`CHIE_READNOSNP, a, 1);
        expect_compack(ut_last_req);
        ut_wait_ret("NC load");
        ut_check_ret(a + 40'h8, ut_line_word(UT_LINE_B, a + 40'h8), "NC load", 1'b1);
        repeat (20) @(posedge clk);
        ut_sc(a, UT_SC_DATA, 1'b0, "after an NC load from the line");
`endif

        expect_quiet(50, "LR/SC cases done");
        ut_finish();
    endtask

    // ── Link deactivation / reactivation ────────────────────────────
    // tx_link_en (rnf_ip_tb) drives the RN-F's tx_link_enable input; the
    // responder runs its CHI link model (u_hnf.link_model_en), so the
    // HN-F side mirrors the RN-F's TX link onto the RN-F's RX link
    // (and activates that RX link itself for a pending snoop),
    // keeps TXLINKACTIVEACK up until every TX credit is back, and returns
    // its own RX credits with LCrdReturn flits.
    localparam int unsigned UT_LINK_TIMEOUT = 2000;     // cycles per link transition

    function automatic string ut_link_states();
        return $sformatf("TXLINKACTIVE req/ack=%0d/%0d RXLINKACTIVE req/ack=%0d/%0d, RN-F tx_state=%02b rx_state=%02b, credits held by the RN-F REQ/RSP/DAT=%0d/%0d/%0d",
                         txlinkactivereq, txlinkactiveack, rxlinkactivereq, rxlinkactiveack,
                         u_dut.rnf_cache.rnf_link.u_rnf_link_handshake_ctl.tx_state,
                         u_dut.rnf_cache.rnf_link.u_rnf_link_handshake_ctl.rx_state,
                         u_hnf.req_crd_cnt, u_hnf.rsp_crd_cnt, u_hnf.dat_crd_cnt);
    endfunction

    // Both directions in Stop (down=1) or Run (down=0).
    function automatic bit ut_link_is(input bit down);
        return down ? (!txlinkactivereq && !txlinkactiveack && !rxlinkactivereq && !rxlinkactiveack)
                    : ( txlinkactivereq &&  txlinkactiveack &&  rxlinkactivereq &&  rxlinkactiveack);
    endfunction

    task automatic ut_link_wait(input bit down, input string why);
        int unsigned c = 0;
        while (!ut_link_is(down) && c < UT_LINK_TIMEOUT) begin @(posedge clk); c++; end
        if (ut_link_is(down))
            ut_pass($sformatf("link %s after %0d cycles (%s)", down ? "down" : "up", c, why));
        else
            ut_fail($sformatf("link not %s %0d cycles after tx_link_enable=%0d (%s): %s",
                              down ? "down" : "up", UT_LINK_TIMEOUT, !down, why, ut_link_states()));
    endtask

    task automatic ut_link_down(input string why);
        int unsigned ret0[3] = ut_lcrdret_cnt;
        ut_info($sformatf("--- deactivate the link (%s) ---", why));
        tx_link_en = 1'b0;
        ut_link_wait(1'b1, why);
        ut_info($sformatf("  LCrdReturn sent by the RN-F: REQ %0d, RSP %0d, DAT %0d",
                          ut_lcrdret_cnt[0] - ret0[0], ut_lcrdret_cnt[1] - ret0[1],
                          ut_lcrdret_cnt[2] - ret0[2]));
    endtask

    task automatic ut_link_up(input string why);
        ut_info($sformatf("--- reactivate the link (%s) ---", why));
        tx_link_en = 1'b1;
        ut_link_wait(1'b0, why);
    endtask

    // CHI-E 14.6: no flit from a transmitter in TxStop, no L-credit from
    // a receiver in RxStop (both handshake signals low).
    always @(posedge clk) if (rst_n && ut_active && u_hnf.link_model_en) begin : ut_link_rules
        if (!txlinkactivereq && !txlinkactiveack && (txreqflitv || txrspflitv || txdatflitv))
            ut_fail("RN-F sent a TX flit with its TX link in Stop");
        if (!rxlinkactivereq && !rxlinkactiveack && (rxrsplcrdv || rxdatlcrdv || rxsnplcrdv))
            ut_fail("RN-F granted an RX L-credit with its RX link in Stop");
    end

    // CHI-E 14.7: TXSACTIVE is high when the first flit of a transaction is
    // sent and stays high until its last flit, so every protocol flit the
    // RN-F sends goes out with it high (LCrdReturn flits are exempt).  All tests.
    always @(posedge clk) if (rst_n && ut_active && !txactive) begin : ut_sactive_rule
        if (txreqflitv && txreqflit[`CHIE_REQ_FLIT_OPCODE_RANGE] != `CHIE_REQLCRDRETURN)
            ut_fail("RN-F sent a TXREQ protocol flit with TXSACTIVE low");
        if (txrspflitv && txrspflit[`CHIE_RSP_FLIT_OPCODE_RANGE] != `CHIE_RSPLCRDRETURN)
            ut_fail("RN-F sent a TXRSP protocol flit with TXSACTIVE low");
        if (txdatflitv && txdatflit[`CHIE_DAT_FLIT_OPCODE_RANGE] != `CHIE_DATLCRDRETURN)
            ut_fail("RN-F sent a TXDAT protocol flit with TXSACTIVE low");
    end

    task automatic ut_t_link_deact_react();
        logic [39:0] a = UT_BASE + 40'h2_0000;      // UD, then snooped after a reactivation
        logic [39:0] b = UT_BASE + 40'h2_0040;      // SC
        logic [39:0] c = UT_BASE + 40'h2_0080;      // load miss issued with the link down
        logic [39:0] d = UT_BASE + 40'h2_00C0;      // store miss in flight when tx_link_enable drops
        logic [39:0] e = UT_BASE + 40'h2_0100;      // snoop injected with the link down
        ut_begin("link_deact_react");
        if (!u_hnf.link_model_en)
            ut_fail("responder link model is off (u_hnf.link_model_en): set before reset");
        ut_link_wait(1'b0, "after reset");

        // Traffic before the first deactivation.
        ut_install_ud(a, UT_LINE_A, UT_DATA_1);
        ut_install_clean(b, UT_LINE_B, 1'b0);
        ut_install_ud(e, UT_LINE_B, UT_DATA_2);
        expect_quiet(50, "lines installed");

        // 1. Idle link: down, stay down, up.  Hits need no link.
        ut_link_down("idle");
        expect_load(a, UT_DATA_1);
        expect_load(b, ut_line_word(UT_LINE_B, b));
        expect_quiet(200, "link down, hits only");
        ut_link_up("idle");
        expect_quiet(50, "link back up, nothing pending");

        // 2. A load miss with tx_link_enable low: the RN-F brings its TX
        //    link up for the request by itself, and takes it down again
        //    once the transaction is complete.
        ut_link_down("before a load miss");
        ut_respond(UT_COMPDATA_SC, UT_LINE_A);
        ut_ret_valid = 1'b0;
        fork do_load(c); join_none
        expect_req(`CHIE_READCLEAN, c, 1);
        expect_compack(ut_last_req);
        wait (ut_ret_valid);
        @(posedge clk);
        ut_check_ret(c, ut_line_word(UT_LINE_A, c), "load miss with tx_link_enable low");
        ut_link_wait(1'b1, "load miss done, tx_link_enable still low");

        // 3. tx_link_enable drops with a transaction in flight: the
        //    ReadUnique is out, its CompData delayed.  The TX link stays
        //    up until the CompAck has gone, then goes down by itself.
        ut_link_up("before a ReadUnique");
        u_hnf.set_response_delay(60);
        ut_respond(UT_COMPDATA_UC, UT_LINE_B);
        fork do_store(d, UT_DATA_1); join_none
        expect_req(`CHIE_READUNIQUE, d, 1);
        tx_link_en = 1'b0;
        ut_info("--- tx_link_enable low with the ReadUnique awaiting CompData ---");
        repeat (40) @(posedge clk);
        if (!txlinkactivereq)
            ut_fail($sformatf("TX link left Run with a ReadUnique outstanding: %s", ut_link_states()));
        else
            ut_pass("TX link held in Run while the ReadUnique is outstanding");
        expect_compack(ut_last_req);
        wait fork;
        u_hnf.set_response_delay(0);
        ut_link_wait(1'b1, "ReadUnique done, tx_link_enable low");
        expect_load(d, UT_DATA_1);
        expect_quiet(50, "store merged into the line");

        // 4. A snoop while the link is down and tx_link_enable low: the
        //    HN-F activates the RN-F's RX link, the RN-F's TX link must
        //    follow (CHI-E 14.6), the snoop is answered and the link goes
        //    back down.
        ut_snoop(`CHIE_SNPCLEANINVALID, e);
        expect_dat(`CHIE_SNPRESPDATA, `CHIE_SNP_RESP_I_PD, UT_SNP_TXNID);
        expect_dat_word(e[5:0], UT_DATA_2);
        ut_link_wait(1'b1, "snoop answered, tx_link_enable low");
        ut_link_up("after the snoop");

        // 5. Another round trip, then a snoop and an eviction-free miss
        //    on the line installed before the first deactivation.
        ut_link_down("second round");
        ut_link_up("second round");
        ut_snoop(`CHIE_SNPSHARED, a);
        expect_dat(`CHIE_SNPRESPDATA, `CHIE_SNP_RESP_SC_PD, UT_SNP_TXNID);
        expect_dat_word(a[5:0], UT_DATA_1);
        repeat (50) @(posedge clk);
        ut_respond(UT_COMPDATA_SC, '0);
        expect_load(e, UT_DATA_2);
        expect_req(`CHIE_READCLEAN, e, 1);
        expect_compack(ut_last_req);
        ut_finish();
    endtask

    // ── TX credit starvation (TXRSP / TXDAT) ────────────────────────
    // The responder normally keeps the RN-F's TX credit counters topped
    // up, so the RN-F never waits for a TXRSP / TXDAT L-credit.  Here the
    // link is cycled with the responder's RSP / DAT credit limits at 0:
    // the RN-F returns every credit on the way down (LCrdReturn) and gets
    // none on the way up.  Then:
    //   1. a CompAck (rx_control, MSHR path) waits for a TXRSP credit
    //   2. a SnpResp (response_encoder, bypass path) waits for one
    //   3. both wait together: the bypass response goes first
    //   4. a SnpRespData waits for TXDAT credits, and stalls again after
    //      its first beat
    // Each grant is a single credit (ut_grant_one_credit), so the RN-F's
    // counter is back at 0 after every flit.  Holds stay well under the
    // responder's 500-cycle snoop-response timeout.
    localparam int unsigned UT_TXCRD_HOLD = 100;          // cycles a response waits for a credit

    function automatic int unsigned ut_rnf_tx_credits(input bit dat);
        return dat ? u_dut.rnf_cache.rnf_link.u_rnf_link_txdat_wrap.txdat_crd_cnt_q
                   : u_dut.rnf_cache.rnf_link.u_rnf_link_txrsp_wrap.txrsp_crd_cnt_q;
    endfunction

    function automatic void ut_check_no_tx_credits(input string why);
        if (ut_rnf_tx_credits(1'b0) != 0 || ut_rnf_tx_credits(1'b1) != 0)
            ut_fail($sformatf("%s: RN-F holds TXRSP/TXDAT credits %0d/%0d, expected none: %s",
                              why, ut_rnf_tx_credits(1'b0), ut_rnf_tx_credits(1'b1), ut_link_states()));
        else
            ut_pass($sformatf("RN-F holds no TXRSP/TXDAT credits (%s)", why));
    endfunction

    // Grant one TXRSP (dat=0) or TXDAT (dat=1) credit and stop granting
    // once the RN-F has spent it: the limit goes back to 0 in the cycle
    // the flit is seen, before the responder's count drops and re-grants.
    task automatic ut_grant_one_credit(input bit dat, input string why);
        int unsigned c = 0;
        ut_info($sformatf("--- grant one %s credit (%s) ---", dat ? "TXDAT" : "TXRSP", why));
        if (dat) u_hnf.set_dat_credit_limit(1); else u_hnf.set_rsp_credit_limit(1);
        do begin @(posedge clk); c++; end
        while (!(dat ? txdatflitv : txrspflitv) && c < UT_TIMEOUT);
        if (dat) u_hnf.set_dat_credit_limit(0); else u_hnf.set_rsp_credit_limit(0);
        if (c >= UT_TIMEOUT)
            ut_fail($sformatf("%s: no %s flit %0d cycles after granting a credit",
                              why, dat ? "TXDAT" : "TXRSP", UT_TIMEOUT));
    endtask

    task automatic ut_t_tx_credit_hold();
        logic [39:0] a = UT_BASE + 40'h3_0000;      // UD, snooped with no TXDAT credits
        logic [39:0] b = UT_BASE + 40'h3_0040;      // load miss: CompAck waits
        logic [39:0] c = UT_BASE + 40'h3_0080;      // absent: SnpResp_I waits
        logic [39:0] d = UT_BASE + 40'h3_00C0;      // load miss: CompAck waits with a SnpResp
        logic [39:0] e = UT_BASE + 40'h3_0100;      // absent: SnpResp_I waits with a CompAck
        ut_begin("tx_credit_hold");
        if (!u_hnf.link_model_en)
            ut_fail("responder link model is off (u_hnf.link_model_en): set before reset");
        ut_link_wait(1'b0, "after reset");
        ut_install_ud(a, UT_LINE_A, UT_DATA_1);
        expect_quiet(50, "line installed");

        // Take every TXRSP / TXDAT credit back.
        u_hnf.set_rsp_credit_limit(0);
        u_hnf.set_dat_credit_limit(0);
        ut_link_down("return the TX credits");
        ut_link_up("no TXRSP / TXDAT credits granted");
        repeat (10) @(posedge clk);
        ut_check_no_tx_credits("link back up");

        // 1. CompAck (MSHR path) with no TXRSP credit.
        ut_respond(UT_COMPDATA_SC, UT_LINE_B);
        ut_ret_valid = 1'b0;
        fork do_load(b); join_none
        expect_req(`CHIE_READCLEAN, b, 1);
        expect_quiet(UT_TXCRD_HOLD, "CompAck waits for a TXRSP credit");
        ut_grant_one_credit(1'b0, "CompAck");
        expect_compack(ut_last_req);
        wait (ut_ret_valid);
        @(posedge clk);
        ut_check_ret(b, ut_line_word(UT_LINE_B, b), "load miss, CompAck delayed");
        repeat (10) @(posedge clk);
        ut_check_no_tx_credits("after the CompAck");

        // 2. SnpResp (bypass path) with no TXRSP credit.
        ut_snoop(`CHIE_SNPUNIQUE, c);
        expect_quiet(UT_TXCRD_HOLD, "SnpResp waits for a TXRSP credit");
        ut_grant_one_credit(1'b0, "SnpResp");
        expect_rsp(`CHIE_SNPRESP, `CHIE_SNP_RESP_I, UT_SNP_TXNID);
        repeat (10) @(posedge clk);
        ut_check_no_tx_credits("after the SnpResp");

        // 3. SnpResp and CompAck waiting together: one credit at a time,
        //    the bypass response (SnpResp) is sent first.
        ut_snoop(`CHIE_SNPUNIQUE, e);
        repeat (20) @(posedge clk);
        ut_respond(UT_COMPDATA_SC, UT_LINE_A);
        ut_ret_valid = 1'b0;
        fork do_load(d); join_none
        expect_req(`CHIE_READCLEAN, d, 1);
        expect_quiet(UT_TXCRD_HOLD, "SnpResp and CompAck wait for TXRSP credits");
        ut_grant_one_credit(1'b0, "SnpResp + CompAck, first");
        expect_rsp(`CHIE_SNPRESP, `CHIE_SNP_RESP_I, UT_SNP_TXNID);
        expect_quiet(20, "CompAck still waits");
        ut_grant_one_credit(1'b0, "SnpResp + CompAck, second");
        expect_compack(ut_last_req);
        wait (ut_ret_valid);
        @(posedge clk);
        ut_check_ret(d, ut_line_word(UT_LINE_A, d), "load miss, CompAck behind a SnpResp");
        repeat (10) @(posedge clk);
        ut_check_no_tx_credits("after the SnpResp + CompAck");

        // 4. SnpRespData with no TXDAT credit, then one beat at a time.
        ut_snoop(`CHIE_SNPCLEANINVALID, a);
        expect_quiet(UT_TXCRD_HOLD, "SnpRespData waits for a TXDAT credit");
        ut_grant_one_credit(1'b1, "SnpRespData, first beat");
        repeat (UT_TXCRD_HOLD / 2) @(posedge clk);
        if (ut_dat_q.size() != 1)
            ut_fail($sformatf("one TXDAT credit granted, %0d DAT beats sent", ut_dat_q.size()));
        else
            ut_pass($sformatf("one TXDAT credit, one beat sent (%0d-beat line)", UT_BEATS));
        u_hnf.set_dat_credit_limit(15);
        u_hnf.set_rsp_credit_limit(15);
        expect_dat(`CHIE_SNPRESPDATA, `CHIE_SNP_RESP_I_PD, UT_SNP_TXNID);
        expect_dat_word(a[5:0], UT_DATA_1);
        expect_quiet(50, "credits restored");
        ut_finish();
    endtask


    // ── Pipeline stall: stage 3 back-pressure holds stage 2 ─────────
    // rnf_pipeline stalls stage 3 when its CPU-port return is not acked
    // (stall_for_cpx_s3) or the response encoder does not take its NoC3
    // message (stall_for_noc3_s3), and then holds whatever is in stage 2
    // (stall_s2 = val_s2 && stall_s3).  Neither happens in normal runs: the
    // core acks every return at once and the response encoder always has
    // TX credits.  Here:
    //   1. the CPU port holds its ack: a load hit's return waits in stage
    //      3 with a store hit behind it in stage 2;
    //   2. same, for a load miss whose fill return waits;
    //   3. NoC3 back-pressure (response encoder plus its one-entry
    //      buffer full), with a request behind the stalled message:
    //      a. a SnpRespData waiting for TXDAT credits holds the encoder
    //         and writebacks wait behind it (data checks only: the second
    //         flush is held at the pipeline input, so stage 3 does not stall);
    //      b. two writebacks waiting for a TXREQ credit fill the encoder and
    //         the buffer, and a snoop's response stalls stage 3.
    // Each part checks that stage 2 was held for the expected cause, and
    // that every result is right once the back-pressure goes away.
    // Holds stay under the responder's 500-cycle snoop-response timeout.
    localparam int unsigned UT_STALL_HOLD = 120;
    localparam logic [63:0] UT_DATA_3 = 64'h3333_4444_5555_6666;
    localparam logic [63:0] UT_DATA_4 = 64'h7777_8888_9999_AAAA;

    // Cycles stage 2 was held, by what stage 3 waited for: the CPU port,
    // or NoC3 with a snoop response (inval / downgrade ack) or a writeback.
    typedef enum int { UT_HELD_CPX, UT_HELD_NOC3_SNP, UT_HELD_NOC3_WB } ut_held_e;
    int unsigned ut_s2_held [3] = '{0, 0, 0};
    always @(posedge clk) if (rst_n && ut_active && u_dut.rnf_cache.pipeline.stall_s2) begin
        if (u_dut.rnf_cache.pipeline.stall_for_cpx_s3) ut_s2_held[UT_HELD_CPX]++;
        if (u_dut.rnf_cache.pipeline.stall_for_noc3_s3) begin
            if (u_dut.rnf_cache.pipeline.l15_noc3encoder_req_type == `L15_NOC3_REQTYPE_WRITEBACK)
                ut_s2_held[UT_HELD_NOC3_WB]++;
            else
                ut_s2_held[UT_HELD_NOC3_SNP]++;
        end
    end

    function automatic string ut_held_name(input ut_held_e k);
        case (k)
            UT_HELD_CPX:      return "CPU-port return";
            UT_HELD_NOC3_SNP: return "NoC3 snoop response";
            default:          return "NoC3 writeback";
        endcase
    endfunction

    function automatic void ut_check_s2_held(input ut_held_e k, input int unsigned base,
                                             input string what);
        int unsigned n = ut_s2_held[k] - base;
        if (n == 0)
            ut_fail($sformatf("%s: stage 2 never held behind a stalled %s", what, ut_held_name(k)));
        else
            ut_pass($sformatf("%s: stage 2 held %0d cycles behind a stalled %s", what, n, ut_held_name(k)));
    endfunction

    // The CPU port holds its ack for UT_STALL_HOLD cycles while the L1.5
    // has a return pending; the return must stay put and not be counted.
    task automatic ut_cpx_hold(input string what);
        logic [`L1_MAX_LINE_WIDTH-1:0] d0;
        int unsigned c = 0;
        while (!l15_transducer_val && c < UT_TIMEOUT) begin @(posedge clk); c++; end
        if (!l15_transducer_val) begin
            ut_fail($sformatf("%s: no return to the CPU port", what));
            return;
        end
        d0 = l15_transducer_data;
        repeat (UT_STALL_HOLD) begin
            @(posedge clk);
            if (!l15_transducer_val || l15_transducer_data !== d0) begin
                ut_fail($sformatf("%s: return dropped or changed while the CPU port held its ack", what));
                break;
            end
        end
        if (ut_ret_valid)
            ut_fail($sformatf("%s: return taken while the ack was held", what));
    endtask

    // The DAT message `txnid` (all its beats) checked out of order: once
    // all its beats are queued (or UT_TIMEOUT), moved to the front of the
    // DAT queue, then expect_dat + the word at `off`.
    task automatic ut_expect_dat_of(input logic [3:0] opcode, input int resp,
                                    input logic [11:0] txnid, input int off,
                                    input logic [63:0] w);
        ut_dat_t mine[$], rest[$];
        int unsigned c = 0, n;
        do begin
            n = 0;
            foreach (ut_dat_q[i]) if (ut_dat_q[i].txnid === txnid) n++;
            if (n >= UT_BEATS) break;
            @(posedge clk);
        end while (++c < UT_TIMEOUT);
        foreach (ut_dat_q[i])
            if (ut_dat_q[i].txnid === txnid) mine.push_back(ut_dat_q[i]);
            else                             rest.push_back(ut_dat_q[i]);
        ut_dat_q = {mine, rest};
        expect_dat(opcode, resp, txnid);
        expect_dat_word(off, w);
    endtask

    task automatic ut_t_pipeline_stall();
        logic [39:0] a = UT_BASE + 40'h3_8000;      // UD: load hit, stores behind it
        logic [39:0] s = UT_BASE + 40'h3_8040;      // UD: store hit in stage 2
        logic [39:0] m = UT_BASE + 40'h3_8080;      // load miss
        logic [39:0] p  = UT_BASE + 40'h3_80C0;     // 3a: UD, snooped: SnpRespData in the encoder
        logic [39:0] h  = UT_BASE + 40'h3_8100;     // 3a: UD, flushed: writeback in the buffer
        logic [39:0] h2 = UT_BASE + 40'h3_8140;     // 3a: UD, flushed: writeback stalls stage 3
        logic [39:0] w  = UT_BASE + 40'h3_8180;     // 3b: UD, flushed: writeback in the encoder
        logic [39:0] w2 = UT_BASE + 40'h3_81C0;     // 3b: UD, flushed: writeback in the buffer
        logic [39:0] q  = UT_BASE + 40'h3_8200;     // 3b: UD, snooped: its response stalls stage 3
        int unsigned c0;
        ut_req_t     r;
        ut_begin("pipeline_stall");
        if (!u_hnf.link_model_en)
            ut_fail("responder link model is off (u_hnf.link_model_en): set before reset");
        ut_link_wait(1'b0, "after reset");
        ut_install_ud(a, UT_LINE_A, UT_DATA_1);
        ut_install_ud(s, UT_LINE_B, UT_DATA_2);
        expect_quiet(50, "lines installed");

        // 1. Load hit, return held at the CPU port, store hit behind it.
        ut_info("--- 1. CPU port holds its ack: load hit, store hit behind it ---");
        c0 = ut_s2_held[UT_HELD_CPX];
        cpx_ack_hold <= 1'b1;
        ut_ret_valid = 1'b0;
        fork
            do_load(a);
            do_store(s + 40'h8, UT_DATA_3);
        join_none
        ut_cpx_hold("load hit");
        ut_check_s2_held(UT_HELD_CPX, c0, "load hit return held");
        cpx_ack_hold <= 1'b0;
        wait fork;
        ut_wait_ret("load hit");
        ut_check_ret(a, UT_DATA_1, "load hit, after the CPU port ack");
        repeat (20) @(posedge clk);
        expect_load(s + 40'h8, UT_DATA_3);
        expect_load(s, UT_DATA_2);
        expect_quiet(30, "hits only");

        // 2. Load miss, its fill return held, store hit behind it.
        ut_info("--- 2. CPU port holds its ack: load miss fill, store hit behind it ---");
        c0 = ut_s2_held[UT_HELD_CPX];
        ut_respond(UT_COMPDATA_SC, UT_LINE_B);
        cpx_ack_hold <= 1'b1;
        ut_ret_valid = 1'b0;
        fork
            do_load(m);
        join_none
        expect_req(`CHIE_READCLEAN, m, 1);
        fork
            do_store(a + 40'h18, UT_DATA_4);
        join_none
        ut_cpx_hold("load miss fill");
        ut_check_s2_held(UT_HELD_CPX, c0, "load miss return held");
        cpx_ack_hold <= 1'b0;
        wait fork;
        expect_compack(ut_last_req);
        ut_wait_ret("load miss");
        ut_check_ret(m, ut_line_word(UT_LINE_B, m), "load miss, after the CPU port ack");
        repeat (20) @(posedge clk);
        expect_load(a + 40'h18, UT_DATA_4);
        expect_load(m + 40'h30, ut_line_word(UT_LINE_B, m + 40'h30));
        expect_quiet(30, "hits only");

        // 3. NoC3 back-pressure.  The pipeline's NoC3 messages (snoop
        //    responses, writebacks) go through a one-entry buffer
        //    (rsp_buffer) to the response encoder, which takes one message
        //    at a time; rx_control hands the pipeline no further snoop
        //    until the snoop's response has gone out.  So stage 3 stalls
        //    on a third message, with one in the encoder and one in the
        //    buffer.
        //  3a. A SnpRespData waiting for TXDAT credits holds the encoder
        //      and a cbo.flush writeback waits in the buffer.  A second
        //      flush is held at the pipeline input (not in stage 2) until
        //      the first writeback leaves, so stage 3 does not stall here:
        //      this part checks the snoop response and both writebacks once
        //      the credits come back.
        ut_info("--- 3a. SnpRespData holds the response encoder, writebacks wait behind it ---");
        ut_install_ud(p,  UT_LINE_A, UT_DATA_1);
        ut_install_ud(h,  UT_LINE_B, UT_DATA_2);
        ut_install_ud(h2, UT_LINE_A, UT_DATA_3);
        expect_quiet(50, "lines installed");
        u_hnf.set_rsp_credit_limit(0);
        u_hnf.set_dat_credit_limit(0);
        ut_link_down("return the TX credits");
        ut_link_up("no TXRSP / TXDAT credits granted");
        repeat (10) @(posedge clk);
        ut_check_no_tx_credits("link back up");
        ut_snoop(`CHIE_SNPUNIQUE, p);
        repeat (30) @(posedge clk);
        ut_respond(UT_COMPDBIDRESP);
        ut_respond(UT_COMPDBIDRESP);
        fork
            begin do_cbo_flush(h); do_cbo_flush(h2); end
            begin repeat (20) @(posedge clk); do_store(s + 40'h10, UT_DATA_1); end
        join_none
        repeat (UT_STALL_HOLD) @(posedge clk);
        if (ut_dat_q.size() != 0 || ut_rsp_q.size() != 0 || ut_req_q.size() != 0)
            ut_fail("CHI traffic while the SnpRespData waited for TXDAT credits");
        else
            ut_pass("writebacks wait behind the SnpRespData");
        u_hnf.set_dat_credit_limit(15);
        u_hnf.set_rsp_credit_limit(15);
        wait fork;
        expect_req(`CHIE_WRITEBACKFULL, h);
        r = ut_last_req;
        expect_req(`CHIE_WRITEBACKFULL, h2);
        repeat (100) @(posedge clk);
        ut_expect_dat_of(`CHIE_SNPRESPDATA,   `CHIE_SNP_RESP_I_PD,  UT_SNP_TXNID,     p[5:0], UT_DATA_1);
        ut_expect_dat_of(`CHIE_COPYBACKWRDATA, `CHIE_COMP_RESP_UD_PD, r.txnid,          h[5:0], UT_DATA_2);
        ut_expect_dat_of(`CHIE_COPYBACKWRDATA, `CHIE_COMP_RESP_UD_PD, ut_last_req.txnid, h2[5:0], UT_DATA_3);
        expect_load(s + 40'h10, UT_DATA_1);
        expect_quiet(30, "store hit");

        //  3b. Two flush writebacks waiting for a TXREQ credit hold the
        //      encoder and the buffer; a snoop's response then stalls
        //      stage 3.
        ut_info("--- 3b. writebacks hold the response encoder: a snoop response stalls stage 3 ---");
        ut_install_ud(q,  UT_LINE_A, UT_DATA_3);
        ut_install_ud(w,  UT_LINE_B, UT_DATA_4);
        ut_install_ud(w2, UT_LINE_A, UT_DATA_2);
        expect_quiet(50, "lines installed");
        u_hnf.set_req_credit_limit(0);
        ut_link_down("return the TX credits");
        ut_link_up("no TXREQ credits granted");
        repeat (10) @(posedge clk);
        c0 = ut_s2_held[UT_HELD_NOC3_SNP];
        ut_respond(UT_COMPDBIDRESP);
        ut_respond(UT_COMPDBIDRESP);
        do_cbo_flush(w);                // its writeback: into the encoder, waits for a TXREQ credit
        do_cbo_flush(w2);               // its writeback: into the buffer
        repeat (20) @(posedge clk);
        ut_snoop(`CHIE_SNPUNIQUE, q);   // its response stalls stage 3
        repeat (10) @(posedge clk);
        fork
            do_store(a + 40'h20, UT_DATA_2);
        join_none
        repeat (UT_STALL_HOLD) @(posedge clk);
        if (ut_req_q.size() != 0 || ut_dat_q.size() != 0)
            ut_fail("a TXREQ went out with no credits, or data before its request");
        ut_check_s2_held(UT_HELD_NOC3_SNP, c0, "snoop response behind two writebacks");
        u_hnf.set_req_credit_limit(15);
        wait fork;
        expect_req(`CHIE_WRITEBACKFULL, w);
        r = ut_last_req;
        expect_req(`CHIE_WRITEBACKFULL, w2);
        repeat (100) @(posedge clk);
        ut_expect_dat_of(`CHIE_COPYBACKWRDATA, `CHIE_COMP_RESP_UD_PD, r.txnid,          w[5:0], UT_DATA_4);
        ut_expect_dat_of(`CHIE_COPYBACKWRDATA, `CHIE_COMP_RESP_UD_PD, ut_last_req.txnid, w2[5:0], UT_DATA_2);
        ut_expect_dat_of(`CHIE_SNPRESPDATA,   `CHIE_SNP_RESP_I_PD,  UT_SNP_TXNID,     q[5:0], UT_DATA_3);
        expect_load(a + 40'h20, UT_DATA_2);
        expect_quiet(50, "pipeline stall cases done");
        ut_finish();
    endtask

    // ── Dispatcher ──────────────────────────────────────────────────
    string ut_test_names[] = '{
        "readclean", "readunique", "cleanunique", "writeback",
        "readnosnp", "writenosnp", "atomic_states", "atomicload",
        "snpshared", "snpclean", "snpunique", "snpcleaninvalid",
        "snpmakeinvalid", "snpunique_empty", "rettosrc_snp",
        "readunique_retry", "cleanunique_retry",
        "separate_response", "snpuniquefwd", "snpcleanfwd", "snppreferunique",
        "reversedataresponse", "mixeddataresponse", "coherencystress",
        "snoop_types", "snoop_types_fwd", "cleanunique_race",
        "cleanunique_credit_race", "snp_wb_conflict", "rx_buffer_fill",
        "wb_burst", "wb_burst_full", "ifill", "link_deact_react", "lrsc",
        "tx_credit_hold", "pipeline_stall"
    };

    // Tests that run the responder's CHI link model: it has to be on
    // from reset (time 0), before the test task starts.
    function automatic bit ut_needs_link_model(input string name);
        return name == "link_deact_react" || name == "tx_credit_hold" ||
               name == "pipeline_stall";
    endfunction

    initial begin : ut_link_model_cfg
        string t;
        if ($value$plusargs("UNIT_TEST=%s", t) && ut_needs_link_model(t))
            u_hnf.set_link_model(1'b1);
    end

    // The RTL feature a test needs, when this RTL lacks it
    // (rnf_ip_features.svh); "" = the test applies.
    function automatic string ut_missing_feature(input string name);
        case (name)
`ifndef RNF_TB_HAS_CLEANUNIQUE
            "cleanunique", "cleanunique_race", "cleanunique_credit_race":
                return "RTL has no CleanUnique (RNF_TB_HAS_CLEANUNIQUE)";
`endif
`ifndef RNF_TB_HAS_RETRYACK
            "readunique_retry", "cleanunique_retry":
                return "RTL has no RetryAck handling (RNF_TB_HAS_RETRYACK)";
`endif
`ifndef RNF_TB_HAS_READNOSNP
            "readnosnp":
                return "RTL issues no ReadNoSnp (RNF_TB_HAS_READNOSNP)";
`endif
`ifndef RNF_TB_HAS_FWD_SNOOPS
            "snpuniquefwd", "snpcleanfwd", "snoop_types_fwd":
                return "RTL has no forwarding snoops (RNF_TB_HAS_FWD_SNOOPS)";
`endif
`ifndef RNF_TB_HAS_EXT_SNOOPS
            "snppreferunique":
                return "RTL has no SnpPreferUnique (RNF_TB_HAS_EXT_SNOOPS)";
`else
`ifndef RNF_TB_HAS_EXCLUSIVE
            "snppreferunique":
                return "RTL has no CHI exclusives (RNF_TB_HAS_EXCLUSIVE)";
`endif
`endif
            default: return "";
        endcase
    endfunction

    task automatic run_unit_test(input string name);
        if (name != "list" && ut_missing_feature(name) != "") begin
            ut_begin(name);
            ut_skip(ut_missing_feature(name));
        end
        case (name)
            "readclean":         ut_t_readclean();
            "lrsc":              ut_t_lrsc();
            "readunique":        ut_t_readunique();
            "cleanunique":       ut_t_cleanunique();
            "writeback":         ut_t_writeback();
            "readnosnp":         ut_t_readnosnp();
            "writenosnp":        ut_t_writenosnp();
            "atomicload":        ut_t_atomicload();
            "snpshared":         ut_t_snpshared();
            "snpclean":          ut_t_snpclean();
            "snpunique":         ut_t_snpunique();
            "snpcleaninvalid":   ut_t_snpcleaninvalid();
            "snpmakeinvalid":    ut_t_snpmakeinvalid();
            "snpunique_empty":   ut_t_snpunique_empty();
            "rettosrc_snp":      ut_t_rettosrc_snp();
            "readunique_retry":  ut_t_readunique_retry();
            "cleanunique_retry": ut_t_cleanunique_retry();
            "separate_response": ut_t_separate_response();
            "snpuniquefwd":      ut_t_snpuniquefwd();
            "snpcleanfwd":       ut_t_snpcleanfwd();
            "snppreferunique":   ut_t_snppreferunique();
            "reversedataresponse": ut_t_reversedataresponse();
            "mixeddataresponse": ut_t_mixeddataresponse();
            "coherencystress":   ut_t_coherencystress();
            "snoop_types":       ut_t_snoop_types();
            "snoop_types_fwd":   ut_t_snoop_types_fwd();
            "cleanunique_race":  ut_t_cleanunique_race();
            "cleanunique_credit_race": ut_t_cleanunique_credit_race();
            "atomic_states":     ut_t_atomic_states();
            "snp_wb_conflict":   ut_t_snp_wb_conflict();
            "rx_buffer_fill":    ut_t_rx_buffer_fill();
            "wb_burst":          ut_t_wb_burst();
            "wb_burst_full":     ut_t_wb_burst_full();
            "ifill":             ut_t_ifill();
            "link_deact_react":  ut_t_link_deact_react();
            "tx_credit_hold":    ut_t_tx_credit_hold();
            "pipeline_stall":    ut_t_pipeline_stall();
            "list": begin
                foreach (ut_test_names[i]) $display("[UNIT_LIST] %s", ut_test_names[i]);
                $finish;
            end
            default: begin
                ut_begin(name);
                ut_fail($sformatf("unknown unit test '%s' (+UNIT_TEST=list shows the names)", name));
                ut_finish();
            end
        endcase
    endtask
