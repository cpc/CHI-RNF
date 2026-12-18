# RN-F IP-level unit tests

Directed tests for the RN-F at IP level (L1.5 + rnf_link, no CVA6). They
are the IP-level counterpart of `run_unittests.sh`, which runs C programs
on CVA6 against the VHDL TB. The harness, the HN-F responder and the
vector sweep are described in [RNF_IP_TESTING.md](RNF_IP_TESTING.md).

Each test sets up a line state, scripts the HN-F answers, drives the CPU
port and checks the CHI flits (opcode, Resp, TxnID, AllowRetry/PCrdType,
CompAck, MemAttr/Order) and the data. It then prints one
`[UNIT] <name> PASS|FAIL|SKIP` line. MEM_ORACLE errors also fail the test.

## Latest results

2026-12-14, 37 tests at CHI DAT width 128, 256 and 512:

```
PASS 80   FAIL 0   TIMEOUT 0   SKIP 31
```

The 31 skips are the 10 tests that need a feature the RTL does not implement,
at every width, plus `reversedataresponse` at 512 (see
[Skipped tests](#skipped-tests)). Coverage of the unit tests together with
the vector sweep and the gem5 co-simulation is in
[RNF_IP_TESTING.md](RNF_IP_TESTING.md#coverage-status).

## Files

| File | Contents |
|---|---|
| `rnf_ip_unit_tests.svh` | the tests (`ut_t_<name>`), the dispatcher `run_unit_test`, the RTL-feature skip map `ut_missing_feature`, the snoop legality model `ut_snp_legal`, and the link-state rules |
| `rnf_ip_ut_checker.svh` | flit monitors, scripted HN-F answers (`ut_respond`), `expect_req/rsp/dat/load/quiet`, `expect_pcrdreturn`, and the checks that run on every flit |
| `rnf_ip_features.svh` | RTL feature switches; a test whose feature is off reports SKIP |
| `rnf_ip_tb.sv` | CPU-port tasks used by the tests: `do_load`, `do_store`, `do_amo` (optional size, default 4 B), `do_cbo_inval`, `do_ifill`; `cpx_ack_hold` holds the CPU-port return ack low |
| `chi_hnf_responder.sv` | the abstract HN-F; the test hooks are listed under [Responder hooks](#responder-hooks-for-the-tests) |
| `../run_rnf_ip_unittests.sh` | compiles once and runs one vsim per test and width |

PCrdReturn is matched from its own queue, because it is not ordered
against the surrounding REQs. LCrdReturn flits (opcode 0) are kept out of
every checker queue and counted in `ut_lcrdret_cnt`.

## Checks on every test

These run whatever the test expects:

- ExpCompAck per CHI-E Table 2-8: required for ReadClean, ReadShared,
  ReadUnique, CleanUnique, MakeUnique, ...; not permitted for CMOs, Evict,
  WriteBack/WriteClean and Atomics.
- AllowRetry=0 only by spending a granted P-Credit of that PCrdType;
  PCrdType=0 when AllowRetry=1; no granted credit left unused at the end.
- Every CPU load or atomic gets a data return. Returns are counted when
  the core acks them (`val && ack`).
- CompAck only after a Comp, CompData or RespSepData for that DBID, never
  after DataSepResp alone.
- Full-line data (CopyBackWrData, SnpRespData) enables all 64 bytes; a
  partial write (NC store, atomic operand) enables exactly the bytes
  written.
- RX link credits: the checker counts RXRSP/RXSNP/RXDAT credits (+1 per
  LCRDV, -1 per FLITV), and a flit the responder sends with none fails the
  test.
- CHI-E 14.7: every TX protocol flit goes out with TXSACTIVE high
  (LCrdReturn flits are exempt).
- CHI-E 14.6, with the responder's link model on: no TX flit while the TX
  link is in Stop, and no RX L-credit while the RX link is in Stop.
- At the end: no unexpected flit is left in any queue, and every scripted
  response was used.
- A covergroup `illegal_bins` hit is a Questa `** Error`, so it fails the
  test when coverage is on.

## Running

```
cd cva6-RNF
QUESTA=/path/to/questa ./run_rnf_ip_unittests.sh            # all tests
./run_rnf_ip_unittests.sh -l                                # list
./run_rnf_ip_unittests.sh -t "readunique snpshared" -s +DBG_TRACE
./run_rnf_ip_unittests.sh -n -j 4 -w     # no recompile, 4 parallel, GUI on failures
./run_rnf_ip_unittests.sh -j 16 -D "128 256 512"           # every CHI data width
make -C tb QUESTA=/path/to/questa rnf-ip-unit UNIT_ARGS='-j 4' RNF_IP_DW="128 256"
./run_rnf_ip_unittests.sh -c -j 16 -D "128 256 512"        # + merged coverage
make -C tb QUESTA=/path/to/questa rnf-ip-unit COVERAGE=1   # same, via make
make -C tb rnf-ip-verilator-unit RNF_IP_DW="128 256 512"   # with Verilator, no coverage
```

A test PASSes only when the TB prints `[UNIT] <name> PASS` and the log has
no Questa error or fatal. The whole suite at three widths takes about 20 s
with `-j 16`.

Logs: `tb/questa_build/unit_logs/dw<N>/<test>.log`. A single test by hand:
`vsim -c work.rnf_ip_tb_ut_opt_dw256 +UNIT_TEST=readunique -do "run -all; quit -f"`.
A seeded stress run: add `+UT_SEED=<n> +UT_ITERS=<n>` to `coherencystress`.

The data width is chosen at elaboration (optimised top
`rnf_ip_tb_ut_opt_dw<N>`); see "Data width" in
[RNF_IP_TESTING.md](RNF_IP_TESTING.md#data-width). The tests answer with
the line images `UT_LINE_A/B`, whose two 32 B halves differ, so a
misplaced beat shows at every width.

### Coverage (`-c`)

The TB is compiled with `COVERAGE=1` (code coverage `+cover=bcestf` and the
`rnf_coverage` bind). Each test saves
`tb/questa_build/unit_cov/dw<N>/<test>.ucdb` (test name `<test>_dw<N>`),
and the UCDBs of the passing tests are merged into
`unit_cov/rnf_ip_unit_dw<N>.ucdb`, plus `rnf_ip_unit_all.ucdb` when several
widths run. Each merge gets a `.summary.txt` and an HTML report
(`unit_cov/html_dw<N>/index.html`, `html_all/`). Failing tests are left
out of the merge; their UCDBs stay in `unit_cov/dw<N>/`. With `-n` the
library must already be a `COVERAGE=1` compile. Per-test contribution:
`vcover ranktest unit_cov/dw256/*.ucdb`.

## Skipped tests

A test prints `[UNIT] <name> SKIP (<reason>)` when it cannot apply. The
runner lists the reason and does not count a skip as a failure.

RTL feature switches (`rnf_ip_features.svh`). The RTL implements none of
these features, so every switch is off and these tests skip at all widths:

| Switch | Tests |
|---|---|
| `RNF_TB_HAS_CLEANUNIQUE` | `cleanunique`, `cleanunique_race`, `cleanunique_credit_race` |
| `RNF_TB_HAS_RETRYACK` | `readunique_retry`, `cleanunique_retry` |
| `RNF_TB_HAS_READNOSNP` | `readnosnp` |
| `RNF_TB_HAS_FWD_SNOOPS` | `snpuniquefwd`, `snpcleanfwd`, `snoop_types_fwd` |
| `RNF_TB_HAS_EXT_SNOOPS`, `RNF_TB_HAS_EXCLUSIVE` | `snppreferunique` |

With a switch off, the tests that run adapt too: a store upgrade expects
ReadUnique instead of CleanUnique, and `coherencystress` and
`snoop_types` use RetryAck and the extended snoop types only when the RTL
has them.

Data width:

| Test | Skipped at | Why |
|---|---|---|
| `reversedataresponse` | 512 | a line is one beat, so there is no order to reverse |

`mixeddataresponse` still runs at 512, but then interleaves whole messages
(a, then b) rather than beats.

## Tests

### Requests and data

| Test | Checks |
|---|---|
| `readclean` | load miss → ReadClean → CompData_SC → CompAck; later loads hit |
| `readunique` | store miss → ReadUnique → CompData_UC → CompAck; stores and loads hit |
| `cleanunique` | store to SC → CleanUnique → Comp_UC → CompAck |
| `writeback` | UD line evicted by same-set loads → WriteBackFull → CopyBackWrData_UD_PD with the stored bytes; a reload returns them |
| `readnosnp` | NC load → ReadNoSnp, data returned, line not allocated |
| `writenosnp` | NC store → WriteNoSnpPtl → NonCopyBackWrData with the right bytes and BE. MemAttr/Order at the CACHED_REGION bounds (below, inside, last word, just above): Normal and unordered inside, Device and ordered outside |
| `ifill` | instruction fills. Cacheable → ReadClean, the requested 32 B half returned to the core (picked by CCID = Addr[5:4]). Non-cacheable → ReadNoSnp, answered with CompData, ReadReceipt + CompData in both orders, and RespSepData + DataSepResp in both orders. In the IO and boot-ROM regions the ReadNoSnp is Device and ordered, and a later ordered request waits for its ReadReceipt however it is delivered; the Normal gaps around these regions are checked too |
| `atomicload` | all eight AtomicLoad variants |
| `atomic_states` | every AMO from every L1 state: I, SC, UC, UD × AtomicLoad ADD/CLR/SET/EOR/SMAX/UMAX/SMIN/UMIN and AtomicSwap (36 cases). The L1.5 sends each AMO as a far atomic and gives up its copy first: SC/UC dropped silently, UD written back with WriteBackFull (before or after the atomic, both accepted). Checks the request and operand, the write-back data, the old value returned, and that a later load misses. Replaces `amoadd_swap` |
| `lrsc` | LR/SC as this RN-F implements it (24 sequences). LR writes a dirty line back, sends ReadUnique and sets the reservation for its 16 B sub-block; SC sends no CHI traffic and writes the L1.5 only while the reservation is held. Checks the SC result word (4 B and 8 B) and that the reservation is lost on a snoop, eviction, flush, another atomic, an NC access, a failed SC and a newer LR (last-LR register) |
| `separate_response` | RespSepData + DataSepResp, both orders, 60 cycles apart, for a load miss (SC) and a store miss (UC): data, CompAck, installed state |
| `reversedataresponse` | CompData beats in reverse DataID order (256: 2, 0; 128: 3, 2, 1, 0), load and store miss; every word of the line checked. SKIP at 512 |
| `mixeddataresponse` | ReadUnique and ReadClean outstanding together, beats interleaved, a's in order and b's reversed (256: a.0, b.2, a.2, b.0; hand-built, `UT_HOLD`); both lines assemble correctly |

### Retry

| Test | Checks |
|---|---|
| `readunique_retry` | RetryAck + PCrdGrant → ReadUnique resent with AllowRetry=0, PCrdType=0 |
| `cleanunique_retry` | store to SC → CleanUnique → RetryAck + PCrdGrant. CleanUnique is *not* resent: the RN-F sends PCrdReturn (PCrdType=0) and the L1.5 reissues the store as a line fill (ReadUnique, AllowRetry=1 → CompData_UC → CompAck); a later load sees the store data |

### Snoops

| Test | Checks |
|---|---|
| `snpshared`, `snpclean` | UD line → SnpRespData_SC_PD with the dirty bytes; the line stays SC (the next store upgrades it) |
| `snpunique`, `snpcleaninvalid` | UD line → SnpRespData_I_PD; the next load misses and gets the dirty bytes |
| `snpmakeinvalid` | UD line → SnpResp_I (no data); the dirty data is discarded |
| `snpunique_empty` | snoop to an absent line → SnpResp_I |
| `rettosrc_snp` | SC line + SnpShared(RetToSrc=1) → SnpRespData_SC with the clean bytes |
| `snpuniquefwd` | UD → CompData_UD_PD to the requester + SnpResp_I_Fwded_UD_PD; SC → CompData_UC + SnpResp_I_Fwded_UC. Forwarded data's TgtID/TxnID/HomeNID/DBID per CHI-E 2.6.3; the line ends I |
| `snpcleanfwd` | UD → CompData_SC to the requester + SnpRespData_SC_PD_Fwded_SC (line to Home); UC → CompData_SC + SnpResp_SC_Fwded_SC; the line stays SC |
| `snppreferunique` | no exclusive: UD → SnpRespData_I_PD. LR (exclusive ReadClean, EXOK) → SnpPreferUnique → SnpResp_SC (line kept); the SC then goes out as an exclusive CleanUnique and stores |
| `snoop_types` | every non-forwarding snoop (SnpShared, SnpClean, SnpOnce, SnpNotSharedDirty, SnpUniqueStash, SnpMakeInvalidStash, SnpUnique, SnpCleanShared, SnpCleanInvalid, SnpMakeInvalid, SnpQuery, SnpPreferUnique) from I, SC, UC and UD, RetToSrc 0 and 1 where allowed (72 cases). The response is checked against the spec tables, then a load and a store probe the state left behind and its data. Without `RNF_TB_HAS_EXT_SNOOPS` only the six basic snoops (SnpShared, SnpClean, SnpUnique, SnpCleanShared, SnpCleanInvalid, SnpMakeInvalid) |
| `snoop_types_fwd` | the same for the forwarding snoops (SnpSharedFwd, SnpCleanFwd, SnpOnceFwd, SnpNotSharedDirtyFwd, SnpPreferUniqueFwd, SnpUniqueFwd; 24 cases), plus SnpPreferUniqueFwd during an exclusive sequence (Table 4-55: CompData_SC + SnpResp_SC_Fwded_SC, line kept, the SC succeeds) |

The legality model (`ut_snp_legal`) accepts every response the CHI-E
tables permit, not only the one the RTL picks, and follows the state the
response reports.

### Races and conflicts

| Test | Checks |
|---|---|
| `cleanunique_race` | store to an SC line, SnpUnique swept from -16 to 128 cycles around it. Each delay is classified before / window / crossed / after. The stored word must survive, the rest of the line must be Home's copy, and after losing the line the RN-F must re-read it with ReadUnique (CHI-E.b Table 4-38) |
| `cleanunique_credit_race` | the same race with the CleanUnique held in rnf_link by withheld TXREQ credits. Its "window" class is the `<I,CleanUnique>` bin of `cg_req_issuance`, which the vector set no longer reaches |
| `snp_wb_conflict` | snoops against a pending WriteBackFull. Rounds 1-3: the WriteBackFull is in the request register waiting for CompDBIDResp; two back-to-back snoops, the first takes the dirty data, the second gets SnpResp_I, and the write-back completes as CopyBackWrData Resp=I with no bytes. Rounds 4-6: TXREQ credits withheld, so the WriteBackFull waits in the response encoder and must be cancelled or sent as Resp=I. Then two rounds (SnpUnique, SnpMakeInvalid) where the snoop reaches the L1.5 before the write-back exists: an NC store writes the UD line back while the snoop waits, and rx_control must answer from the write-back data. Each round tries NC-store delays until it hits that window (none: FAIL). The dirty line must reach Home exactly once |
| `coherencystress` | random loads, stores and snoops (the six snoop types the RTL implements; all 18 with the snoop feature switches on) on 6 lines against a state and memory model; random UC/SC/UD_PD data, beat order, separate response, RetryAck and delay. Snoop responses accepted per CHI-E Tables 4-41..4-56 and 4.9 (SD excluded, the L1.5 is MESI). `+UT_SEED=<n> +UT_ITERS=<n>` (defaults 1, 200) |

### Buffers, back-pressure and link layer

| Test | Checks |
|---|---|
| `rx_buffer_fill` | fills rx_control's RXSNP and RXRSP buffers: four back-to-back snoops (one in rx_control, the rest buffered or waiting for credit), then a CompDBIDResp, a RespSepData and two snoops behind a snoop in progress, so both buffers are full at once. Occupancy is probed in the DUT; a phase that never fills its buffer fails |
| `wb_burst` | 4 dirty lines evicted back to back with every WriteBackFull held (no CompDBIDResp): each has a request-register entry, the outstanding TxnIDs differ, each CopyBackWrData carries its own line, and memory ends with every line |
| `wb_burst_full` | the same with 8 evictions, more than the request register holds. Once the register has been full for 200 cycles the oldest write-back is completed (fails if the register never fills) |
| `tx_credit_hold` | with no TXRSP/TXDAT credits, a CompAck, a SnpResp, both together (SnpResp first: the bypass path has priority) and a SnpRespData are held until a credit is granted; none is lost or duplicated. Uses the link model |
| `link_deact_react` | link down and up via `tx_link_en` with the link model on from reset: traffic before deactivation, a load miss issued with the link down, a store miss in flight when `tx_link_enable` drops, a snoop injected with the link down (the HN-F wakes the link). The link must reach the expected state within the timeout, with every L-credit returned |
| `pipeline_stall` | rnf_pipeline holds stage 2 when stage 3 stalls, which normal runs never produce: the CPU port withholds its ack for a load hit and for a fill with a store behind it; a SnpRespData waits for TXDAT credits with write-backs behind it; two write-backs wait for a TXREQ credit, so a snoop response stalls stage 3. Each part checks the cause of the hold and the results once the back-pressure is gone |

## Responder hooks for the tests

`chi_hnf_responder.sv` functions the tests use beyond the default
answers:

- `set_next_response_opts(resperr, beat_rev, sep)`: RespErr, reversed
  beats, separate response.
- RESP_HOLD with `send_rsp_flit` / `send_dat_flit` for hand-built answers
  (these bypass the snoop/completion ordering).
- `preload_line`: a full 64 B image, different bytes per half.
- FwdNID/FwdTxnID on `try_inject_snoop`.
- `set_req_credit_hold` / `set_req_credit_limit`: stop TXREQ credit
  grants so the next request waits in rnf_link
  (`cleanunique_credit_race`, `snp_wb_conflict`, `pipeline_stall`).
- `set_datasend_hold`: withhold TXDAT credits after a DBIDResp.
- `set_link_model(1)` (or `+HNF_LINK_MODEL`): the CHI link-layer model;
  a test that needs it from reset is listed in `ut_needs_link_model`.
- `set_rsp_credit_limit` / `set_dat_credit_limit` (link model only,
  default 15): credits are granted while the RN-F holds fewer than the
  limit, so 0 stops granting and 1 lets one credit out per flit sent.
