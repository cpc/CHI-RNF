# RN-F IP-level testing

CVA6-less harness that drives the L1.5 + rnf_link directly. The CPU
side is poked via the transducer interface; the CHI side is answered
by an abstract HN-F (`chi_hnf_responder.sv`). Stimulus is replayed
from Murphi-derived vectors in `testgen/vectors_rnf*/`, and directed unit
tests run on the same harness.

The unit tests (list, checks, running, coverage, skips) are described in
[RNF_IP_UNIT_TESTS.md](RNF_IP_UNIT_TESTS.md).

## Status

Current RTL and testbench, December 2026:

| Run | Result |
|---|---|
| Unit tests, 37 tests × DW 128/256/512 | 80 PASS / 0 FAIL / 31 SKIP (rerun 2026-12-16) |
| Compressed vector set `vectors_rnf_prefix_shared`, DW 256 | 218/218 PASS (2026-12-16) |
| The same under Verilator 5.055-devel (no coverage) | unit tests 80 / 0 / 31; vectors 218/218 at DW 128, 256 and 512 (2026-12-16) |
| gem5 + Questa co-simulation, 1/2/4 cores, DW 512 | 34/35, 17/17, 17/17 (2026-12-10; `test_07` is the known LR/SC test assumption) |
| Functional coverage | 222/222 bins, from the compressed sweep alone |
| RN-F code coverage, IP + cosim, class A+B exclusions | statements 99.07%, branches 94.17%, conditions 78.46%, expressions 84.01% |

Details in [Coverage status](#coverage-status).

## Layout

- `rnf_ip_tb.sv`: DUT instantiation, CPU-port tasks (`do_load`,
  `do_store`, `do_amo`, `do_cbo_inval`, `do_ifill`), vector replay, smoke
  pre-roll, memory oracle. Drives `tx_link_enable` (tests may clear it)
  and can hold the CPU-port return ack low (`cpx_ack_hold`).
- `chi_hnf_responder.sv`: programmable HN-F: TX/RX flit glue, credit
  tracking, optional CHI link-layer model, response FSM, snoop injection
  API.
- `rnf_ip_features.svh`: RTL interface and feature switches (see
  [RTL feature switches](#rtl-feature-switches)).
- `rnf_coverage/`: `rnf_phase_tracker` infers each line's L1 state from
  CHI traffic; `rnf_coverage` defines six covergroups.
- `rnf_ip_ut_checker.svh`, `rnf_ip_unit_tests.svh`,
  `../run_rnf_ip_unittests.sh`: unit tests, see
  [RNF_IP_UNIT_TESTS.md](RNF_IP_UNIT_TESTS.md).
- `testgen/run_all_rnf.sh`: parallel vsim sweep; pre-vopts once with
  `+cover`, merges per-vector UCDBs.
- `testgen/coverage/`: the full coverage flow (IP sweep + unit tests,
  exclusions, union with the gem5 co-simulation); see its `README.md`.

## Running the vector sweep

```
QUESTA=/path/to/questa make rnf-ip-compile          # COVERAGE=1 optional: code coverage
cd testgen
python3 gen_from_rnf.py --vectors                    # generate vectors_rnf/ (needs rumur)
./run_all_rnf.sh                                     # full vector sweep; COVERAGE=1 optional (merged UCDB)
PATTERN='UD_*' ./run_all_rnf.sh                      # a subset
DW=128 PAR_JOBS=16 ./run_all_rnf.sh                  # at another CHI data width
EXTRA_PLUSARGS=+USE_TRIGGERS ./run_all_rnf.sh        # extra vsim plusargs
VEC_DIR=vectors_rnf_prefix_shared PATTERN='hub_*.txt' ./run_all_rnf.sh   # compressed set
```

The scripts need `MTI_VCO_MODE=64` where `$QUESTA/bin/vsim` would
otherwise start the 32-bit kernel (every vector then "fails" with 0
events).

Each vector ends PASS, FAIL, HANG (an L1.5 no-ack-timeout; was counted as
PASS before) or TIMEOUT. `+USE_TRIGGERS` makes each vector event wait for
the RN-F phase it was generated for; the coverage runs use it.

The sweep runs at one CHI data width per call (`DW=128|256|512`, default
256; see [Data width](#data-width)). At 256 the logs go to
`run_all_rnf_logs/` and the merged UCDB to `run_all_rnf_cov_merged.ucdb`;
any other width uses `run_all_rnf_dw<N>_logs/` and
`run_all_rnf_dw<N>_cov_merged.ucdb`.

`vectors_rnf/` is generated, not committed (`testgen/.gitignore`).
`gen_from_rnf.py` model-checks `murphi_rnf/rnf_fsm.m` with rumur
(`$RUMUR`, else `rumur` on `PATH`) and writes one vector per
(reachable state, DRIVE event) pair: 8,375 vectors from 5,250 states with
the model's RTL constants set for this RTL. `--summary` prints the counts without writing files;
`--outdir DIR` writes the set elsewhere (default `vectors_rnf/`, which it
replaces). Variants:

- `gen_from_rnf_prefix_shared.py` → `run_prefix_shared_sweep.sh`: the
  compressed set (218 hub vectors, 22,860 events) that reaches all 222
  bins. `topup_prefix_shared.py` and `minimal_topup.py` add vectors for
  bins a base run misses.
- `gen_from_rnf_2switch.py`: pairs of DRIVE events → `vectors_rnf_2switch/`.
- `gen_from_rnf_race.py`.
- `gen_random_vectors.py --match-dir DIR`: random vectors over exactly the
  DRIVE events of a directed set (used for the convergence comparison,
  `run_random_seeds.sh`).

Point `run_all_rnf.sh` at another set with `VEC_DIR=...`.

Smoke (no vector): `make rnf-ip-sim`. Add `+DBG_TRACE` for a flit dump.

## Running with Verilator

The IP testbench also builds with Verilator 5.054 or later (tested with
5.054 and 5.055-devel). The flow has no coverage:
code and functional coverage stay with Questa.

```
cd cva6-RNF/tb
make rnf-ip-verilator                         # build questa_build/verilator_dw256/rnf_ip_tb
make rnf-ip-verilator RNF_IP_DW="128 256 512" # one binary per width
make rnf-ip-verilator-unit                    # all unit tests, logs in verilator_dw<N>/unit_logs
make rnf-ip-verilator-sim VL_ARGS=+UNIT_TEST=lrsc
make rnf-ip-verilator-sim VL_ARGS="+VECTOR=$PWD/testgen/vectors_rnf_prefix_shared/hub_I_AWAIT_COMP_AtomicLoad.txt +USE_TRIGGERS"
```

`rnf-ip-verilator-unit` judges a test as the Questa runner does
(`[UNIT] <name> PASS` and no `%Error`/`%Fatal`) and exits non-zero on a
failure. There is no Verilator sweep script; a vector passes when its log
has `[REPLAY] === ... done:` and none of `no-ack-timeout`,
`[MEM_ORACLE]`, `SNP_MON ... violation` or `%Error`, the checks
`run_all_rnf.sh` makes:

```
for v in testgen/vectors_rnf_prefix_shared/hub_*.txt; do
    questa_build/verilator_dw256/rnf_ip_tb +VECTOR=$PWD/$v +USE_TRIGGERS > /tmp/$(basename $v .txt).log 2>&1
done
```

`VERILATOR=<path>` picks the binary, `VL_JOBS` the parallel C++ jobs and
`VL_OPT` the C++ optimisation level (default `-O0`: Verilator 5.054 emits
one very large function for this testbench that gcc compiles far too
slowly above `-O0`).

The CPU-port tasks wait with bounded loops rather than `fork`/`join_any` +
`disable`: a disabled timeout branch could outlive its call, which delayed
a later `wait fork` under Questa and ended the next call's `join_any` early
under Verilator.

### Murphi model

`murphi_rnf/rnf_fsm.m` follows the same rules as the responder:

- Snoops are injected only where `SnpInjectLegal()` holds, and completions
  wait for `rx_snp = rx_None` (invariant `NoSnoopAfterCompletion`).
- A store or SC to a Shared line, CBO.zero and an LR use ReadUnique, as
  the RTL does (`RTL_CLEANUNIQUE` and `RTL_EXCLUSIVE` false).
- No non-cacheable loads (`RTL_READNOSNP` false): the L1.5 sends nothing
  on CHI for them.
- CopyBack completes with CompDBIDResp + CopyBackWrData only. ReadClean
  never gets dirty data but may get CompData_UC
  (`Env_CompData_UC_for_ReadClean`, CHI-E.b Table 4-5), so UC lines are
  reached through a load.
- SnpCleanInvalid has no RetToSrc=1 form; RetToSrc snoops are enabled.
- The TXREQ credit hold was dropped from the model: the unit test
  `cleanunique_credit_race` reaches the `<I,CleanUnique>` window directly.

## RTL feature switches

The testbench, unit tests, covergroups and Murphi model can also check
CHI features the RTL does not implement. Each such feature has one switch
per tool, off for this RTL:

- `rnf_ip_features.svh`: `RNF_TB_LEGACY_CORE_IF` (on: the RTL's four
  64-bit big-endian core data ports; `rnf_ip_tb.sv` rebuilds the
  little-endian return vector the checkers use) and one switch per
  feature: CleanUnique, RetryAck, ReadNoSnp, the extra snoop types,
  forwarding snoops, CHI exclusives. Any switch can be set with
  `+define+...`.
- Unit tests whose feature is off report SKIP.
- `rnf_coverage.sv`: the CleanUnique bins are `ignore_bins` without
  CleanUnique.
- `rnf_fsm.m`: `RTL_CLEANUNIQUE`, `RTL_EXCLUSIVE`, `RTL_READNOSNP`.

## HN-F responder

### Snoop / completion ordering

`chi_hnf_responder.sv` follows CHI-E.b 4.11.2, as a real Home does:

- a completion (Comp, CompData, CompDBIDResp, RespSepData, first
  DataSepResp beat) to a line is held while a snoop to that line is
  unanswered (RetryAck, PCrdGrant and DBIDResp are not held);
- a snoop is held from a completion to its line until the CompAck (or the
  CopyBack WriteData) arrives, and while an earlier snoop to the line is
  unanswered.

So a snoop still crosses the RN-F's request: it arrives while the
request is pending, before any completion (5.6.1, CopyBack-snoop hazard),
but never between a completion and its CompAck / WriteData. A hold of
1000 cycles is reported as `** Error: [HNF] ... held` (a deadlock: the
RN-F must answer snoops without waiting for its own request).
`+HNF_ORDER_TRACE` logs every table update and hold; `+HNF_NO_SNP_ORDER`
restores the old unordered behaviour (not CHI-legal). Flits hand-built
with `send_rsp_flit` / `send_dat_flit` bypass the ordering.

### Response directives: one per REQ

The responder answers its REQ queue in order. Each REQ gets exactly one
directive, from one of two places:

- **pre-arm** (`set_next_response_*(...)`, the default): "answer the next REQ
  I am about to cause": the pre-roll, probes, exerciser and directed tests.
  It waits in its own slot and is attached to the next REQ that arrives whose
  opcode it fits (CompData to a read, Comp to a dataless REQ, CompDBIDResp to
  a write, ...); a REQ it does not fit leaves it pending.
- **head arm** (`set_next_response_*(..., 1'b1)`): answers the oldest queued
  REQ that has no attached directive (`u_hnf.head_needs_directive`). The
  vector replay (`req_responder` in `rnf_ip_tb.sv`: the next `Env_*` event
  shaped by the REQ's opcode, else the opcode default) and the unit-test
  harness arm this way.

Previously one slot served both, armed when a REQ appeared on the wire: a REQ
issued while the previous directive was unconsumed got none, every later REQ
got its predecessor's answer (a WriteBackFull answered with an atomic's
DBIDResp + CompData), and the RN-F wedged whenever two REQs were outstanding.

An atomic's old value (AtomicLoad, AtomicSwap) comes from the responder's
memory, like a read's CompData: Home's copy, seeded from the directive's
line image only for a line Home has never seen. CompData carries
CCID = Addr[5:4] (CHI-E 13.10.13); the RN-F picks the 32 B half of an
instruction fill by it.

### Credits and the link layer

- TXREQ credits are granted up to the CHI limit of 15 outstanding
  (granting every cycle wrapped the RN-F's 4-bit counter).
  `set_req_credit_hold` / `set_req_credit_limit` stop the grants, so the
  RN-F's next request waits in rnf_link with the L1.5's decision already
  made. `set_datasend_hold` withholds TXDAT credits after a DBIDResp.
- RX side: the responder sends only on the credits left after any flit
  sent this cycle (the count drops one cycle after FLITV, so back-to-back
  flits could spend the same last credit).
- Link model (`set_link_model(1)` or `+HNF_LINK_MODEL`, off by default;
  set it before reset): on the RN-F's TX side, TXLINKACTIVEACK drops only
  after every granted L-credit is back, and credits are granted only in
  RxRun, with exact counts per channel. On the RX side, RXLINKACTIVEREQ
  follows the RN-F's TX link or a pending snoop (the HN-F wakes the
  link), protocol flits go only in TxRun, and every held credit is
  returned with LCrdReturn in TxDeactivate (CHI-E 14.6).
  `set_rsp_credit_limit` / `set_dat_credit_limit` cap the TXRSP/TXDAT
  credits under the model.
- LCrdReturn flits (opcode 0) are kept out of the responder's snoop and
  write-data tracking, the TB's monitors, `rnf_coverage` and
  `rnf_phase_tracker`.

### Memory oracle

- Non-allocating read data (ReadNoSnp / ReadOnce, i.e. NC loads) is kept
  apart from the cached line image: NC load returns are checked against
  what the HN-F sent for them, and that data never replaces the cached
  image that CopyBack / SnpRespData / cacheable loads are checked against.
- The end-of-vector SnpRespData exerciser is excluded from the oracle by
  its own line (`exerciser_touched`), not for the time it runs: the
  vector's last fills can still be arriving then.
- Each snoop's line is recorded by TxnID, so SnpRespData is checked
  against its own snoop when several are outstanding.
- A store waiting on its upgrade (CleanUnique or a ReadUnique fill) is
  not expected in the data of a snoop that crosses it (CHI-E.b 4.11.1). A
  store whose fate depends on the snoop answer is saved: a dataless
  SnpResp restores it, SnpRespData drops it.
- The CPU-port load-return check samples `val && ack`.

## Data width

The CHI DAT width is `parameter CHIE_DATA_WIDTH_PARAM` of `rnf_ip_tb`
(default 256; `CHIE_BE_WIDTH_PARAM` follows as width/8). The TB passes it
to the DUT (`rnf_cache_wrap`), the responder and the coverage bind, so one
value sets the whole build. It is chosen at elaboration, without
recompiling:

| Flow | Knob | Optimised top |
|---|---|---|
| unit tests | `-D "128 256 512"` or `DW=...` | `rnf_ip_tb_ut_opt_dw<N>` |
| vector sweep | `DW=<N> testgen/run_all_rnf.sh` | `rnf_ip_tb_opt_dw<N>` |
| `make rnf-ip-sim` / `rnf-ip-wave` / `rnf-ip-unit` | `RNF_IP_DW=<N>` | (vsim) |
| `make rnf-ip-verilator*` | `RNF_IP_DW=<N>` | `questa_build/verilator_dw<N>/rnf_ip_tb` |

The Questa flows pass `-G/rnf_ip_tb/CHIE_DATA_WIDTH_PARAM=<N>`, the
Verilator one `-GCHIE_DATA_WIDTH_PARAM=<N>` at build time. Questa ignores
the dotted form `-G rnf_ip_tb.CHIE_DATA_WIDTH_PARAM=...` with only a
warning (vopt-3040), so the scripts treat that warning as fatal for any
width but the default. Widths other than 128, 256 and 512 stop at
elaboration (`$fatal` in `rnf_ip_tb`).

What changes with the width: a 64 B line is 4, 2 or 1 DAT beats, with
DataIDs 0-1-2-3, 0-2 or 0 (DataID counts 16 B chunks); a transfer of up to
one beat (ReadNoSnp, atomics, WriteNoSnpPtl) is one flit whose DataID is
`addr[5:4]` rounded down to a beat. The responder, the memory oracle and
the checker derive all of this from the parameter.

Coverage (`COVERAGE=1`): `make rnf-ip-sim` saves `rnf_ip_cov.ucdb` at 256 and
`rnf_ip_cov_dw<N>.ucdb` otherwise; the sweep's merged UCDB is per width as
described above. Merge UCDBs of different widths only deliberately.

## Coverage status

Run of 2026-12-10 on the current RTL, testbench and exclusions. Method
and scripts: `testgen/coverage/README.md`.

Stimulus: the compressed vector set (218 vectors, DW 256,
`+USE_TRIGGERS`), the unit tests at DW 128/256/512, and the gem5 + Questa
co-simulation (DW 512; `ds_*` and `app_*` on 1, 2 and 4 cores, `test_*`
on 1 core).

Functional coverage: **222/222 bins** of the six covergroups, from the
compressed sweep alone. The directed set reaches 100% at 13,935 DRIVE
events; random vectors over the same events reach at most 204/222
(10 seeds × 1,500 vectors).

RN-F code coverage (instance `/rnf_ip_tb/u_dut`, recursive, FSM
exclusion). Exclusions: `testgen/coverage/excl_spec.tsv`, class A = dead
by construction, class B = no agent can produce the stimulus.

| | Statements | Branches | Conditions | Expressions |
|---|---|---|---|---|
| IP alone, no excl | 94.29% (3928/4166) | 87.12% (1292/1483) | 72.40% (299/413) | 81.80% (409/500) |
| IP alone, excl A+B | 98.42% (3928/3991) | 92.95% (1292/1390) | 76.67% (299/390) | 82.79% (409/494) |
| IP + cosim, no excl | 94.91% (3954/4166) | 88.27% (1309/1483) | 74.09% (306/413) | 83.00% (415/500) |
| IP + cosim, excl A+B | **99.07%** (3954/3991) | **94.17%** (1309/1390) | **78.46%** (306/390) | **84.01%** (415/494) |
| NorCAS'26 paper (Fig. 5 data) | 94.15% | 78.81% | 61.21% | 59.34% |

FSM states 34/34; FSM transitions 54/69 (IP), 55/69 (IP + cosim).

Per block, IP + cosim, excl A+B:

| Block | Statements | Branches | Conditions | Expressions |
|---|---|---|---|---|
| buffers | 100.0% | 96.8% | 97.9% | 80.0% |
| request_register | 100.0% | 100.0% | 100.0% | - |
| response_encoder | 99.6% | 94.6% | 80.0% | 100.0% |
| rnf_link | 98.1% | 96.8% | 69.2% | 88.3% |
| rnf_mshr | 100.0% | 88.9% | 77.8% | - |
| rnf_pipeline | 98.4% | 94.5% | 86.5% | 80.1% |
| rnf_tx_activity | 100.0% | 100.0% | 100.0% | 100.0% |
| rx_control | 99.7% | 89.5% | 63.6% | 96.6% |
| storage | 100.0% | 100.0% | - | - |
| txreq_encoder | 100.0% | 98.0% | 100.0% | 100.0% |

rnf_pipeline's 27 uncovered statements: 21 on the non-cacheable load path
(this RTL has no NC loads), 4 in the unreachable upper-half IFILL arm, 2
in the predecode error-case fallbacks.

The earlier status (66% `cp_trigger`, `SNP_respdata` never reached) is
out of date: every bin is now hit. RetToSrc snoops are in the model, and
SnpRespData from a clean SC/UC line with RetToSrc=1 counts as a
transition.

## Notable env fixes

- Default HN-F answers (`program_default_response`, shared by the
  auto-responder and the unit tests) corrected per CHI-E opcode:
  CleanUnique (0x0b) / MakeUnique (0x0c) → Comp_UC (were Comp_I, and
  0x0c fell through to CompData); 0x0a is MakeInvalid and 0x00 is
  ReqLCrdReturn (was labelled Evict, got a Comp), so credit returns now
  get no answer; WriteBackPtl → CompDBIDResp.
- Responder directive and request are snapshotted per transaction.
  Arming the next response (`set_next_response_*`) while one was held in
  `resp_delay` overwrote it: the replay exerciser turned a CleanUnique's
  Comp_UC into an illegal Comp_I and the RN-F dropped the store (the
  `I_AWAIT_COMPACK_CLEAN_*` + SnpClean/SnpShared failures). REQs are now
  queued (16 deep) instead of a single capture register that a second
  outstanding REQ overwrote. `have_directive` clears when the directive
  is consumed, not when the transaction completes.
- TB fixes: `SNP_MON` retires a snoop on SnpRespFwded too (it
  only knew SnpResp / SnpRespData*); the oracle drops the line on
  SnpUniqueFwd, SnpPreferUnique(Fwd) and the stash snoops (SnpUniqueStash,
  SnpMakeInvalidStash) like the other invalidating snoops,
  and records DataSepResp data like CompData.
- The responder no longer captures credit returns (ReqLCrdReturn 0x00,
  PCrdReturn) as requests: a PCrdReturn (TxnID 0) arriving between a
  REQ and its answer overwrote the captured TxnID/line.
- DBIDResp opcode was `5'h03` (RetryAck); now `CHIE_DBIDRESP` (`5'h06`).
- `DBID` and `HOMENID` populated so WriteBack data and CompAck route.
- RX credit counters initialised to `XP_LCRD_NUM_PARAM` (15) per CHI
  link-layer convention; `RX*FLITV` is credit-gated, on the credits left
  after a flit sent in the same cycle.
- TXREQ credits capped at 15 outstanding (granting every cycle wrapped
  the RN-F's 4-bit counter).
- Atomic old value taken from Home's copy, not the directive's image (an
  AMO on a UD line, written back first, returned zeros).
- Snoop opcodes via `CHIE_SNP*` macros (the spec values used before
  were undefined in this codebase).
- `Env_CompData_{clean,dirty}` mapped opcode-aware: ReadClean→SC/SD_PD,
  ReadUnique→UC/UD_PD. Was always UC/UD_PD.
- `SW_enqueue_ReadUnique` dispatches via `do_store` so the RN-F issues
  CHI ReadUnique (`07`) instead of always ReadClean (`02`).
- One requester on the transducer → L1.5 port at a time: forked SW ops in
  chained vectors drove it together and caused no-ack-timeouts.
- Coverage tracker: the L1 state is inferred per 64 B line (one global
  state carried one line's state over to the next), and transitions are
  compared per line, triggered by that line's own completion or snoop
  response. The SC upgrade (SC → UC/UD on its completion) is one bin.
- Vector replay appends a directed store+SnpClean exerciser and a
  `do_cbo_inval` drain so queued snoops retire before `$finish`.
