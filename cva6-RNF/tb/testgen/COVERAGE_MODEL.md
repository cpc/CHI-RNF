# Functional coverage model

Reference for the six covergroups of the IP-level RN-F testbench: what each
samples, how many bins it has and why. Every count below is derived from
the bin declarations and matches the Questa report.

Source of truth: `../rnf_coverage/rnf_coverage.sv` (bin declarations) and
`../rnf_coverage/rnf_phase_tracker.sv` (the transaction and line state it
samples). RTL feature switches in `../rnf_ip_features.svh` change some
bins; the counts here are for this RTL, with every switch off (see
[Feature switches](#7-feature-switches)).

Numbers are from the coverage run of 2026-12-10: the compressed vector set
(`vectors_rnf_prefix_shared`, 218 vectors, `+USE_TRIGGERS`) plus the unit
tests at CHI DAT width 128, 256 and 512. How to rerun it:
`coverage/README.md`.

---

## 1. Result

```
  covergroup              bins   covered
  cg_l1_transitions         27        27
  cg_snoop_decisions        62        62
  cg_tx_lifecycle           11        11
  cg_tx_transient           20        20
  cg_race_intersections     42        42
  cg_req_issuance           60        60
  -----------------------------------------
  total                    222       222    100%
```

The sweep alone covers all 222 bins; the unit tests add hits but no new
bins. Directed vectors reach 100% after 13,935 DRIVE events. Random vectors
over the same event alphabet reach at most 204/222 in 10 seeds of 1,500
vectors (`COMPARISON_DIRECTED_VS_RANDOM.md`).

Two Questa rules apply when reading partial results:

```
  cross:       bins  = product(|Di|) - excluded cells
  covergroup:  pct   = MEAN of its coverpoint and cross pcts   (not sum/sum)
```

All member weights are 1. With everything at 100% the two readings agree,
but on a partial run the covergroup percentage (what `vcover` prints as
`TOTAL COVERGROUP COVERAGE`) and the bin ratio can differ by many points.
Quote the one you mean.

---

## 2. Alphabets

```
  S  = {I, SC, UC, UD}                          L1 states                4
  G  = {REQ_complete, SNP_resp, SNP_respdata}   transition triggers      3
  O  = {SnpClean, SnpShared, SnpUnique,
        SnpCleanInvalid, SnpMakeInvalid}        snoop opcodes            5
  R  = {SR_I, SR_SC, SR_I_D, SR_SC_D,
        SR_I_PD, SR_SC_PD}                      snoop responses          6
  Ps = {idle, rsp, dsend, comp}                 tx phase at a snoop      4
  P  = {rsp, dsend, comp, ack_cl, ack_dy}       outstanding tx phases    5
  Pr = {rsp, dsend, comp}                       phases a race can meet   3
  T  = {ReadClean, ReadUnique,
        WriteBackFull, AtomicLoad}              tx ops                   4
  E  = {READ_CLEAN, READ_DIRTY, DATALESS,
        WRITE_SPLIT, WRITE_COMBINED}            completion shapes        5
  Q  = {ReadClean, ReadUnique, WriteBackFull,
        WriteNoSnpPtl, AtomicLoad_* (8),
        AtomicSwap}                             REQ opcodes             13
```

Notes on the sizes:

- `S` has no SD. The L1.5 state is two-bit MESI (I/S/E/M, read as
  I/SC/UC/UD), so SharedDirty cannot exist; every SD bin is an
  `ignore_bins`.
- `R` is the CHI Resp field of the RN-F's answer: `{PassDirty, final
  state}`, with I and SC the only final states these five snoops allow.
  `_D` is SnpRespData without PassDirty (clean data, RetToSrc=1); `_PD`
  passes dirty data.
- `T` and `Q` leave out CleanUnique (no such request in this RTL) and
  every opcode no RTL source assigns (`illegal_bins`, see section 5).
  `T`'s `OtherCoh` and `Q`'s `OtherOp` are `default` bins, which the LRM
  excludes from the bin count and from crosses.
- `Ps` and `Pr` leave out the two CompAck phases: CHI-E.b 4.11.2 bars Home
  from snooping a line between sending a completion and receiving its
  CompAck, and the HN-F responder follows that.

---

## 3. Covergroups

### cg_l1_transitions: L1 state changes (27 bins)

Sampled per 64 B line, when the line's MESI state at a pipeline lookup
(`tagcheck_state_s2`, probed in the DUT, not inferred) differs from the
same line's state at its previous lookup. The trigger is that line's last
CHI event: a completion for a request to it (CompData, DataSepResp,
RespSepData, Comp, CompDBIDResp) or the RN-F's SnpResp / SnpRespData to a
snoop of it. A change is gated by `sample_enable` at its causing event,
not at the lookup that reveals it.

```
   x_trans  =  S x S x G                          4 * 4 * 3  =  48
   minus  self-loops (sampled only on a change)   4 * 3      -  12
   minus  snoop from I (nothing to demote)        3 * 2      -   6
   minus  dataless SnpResp from UD ending SC                 -   1
   minus  snoop promotes to UC/UD (SNP_resp)                 -   4
   minus  snoop promotes to UC/UD (SNP_respdata)             -   4
   sc_upgrade: <SC, UC|UD, REQ_complete> is one bin  2 -> 1  -   1
   minus  REQ: UC -> SC, UC -> UD                            -   2
   minus  REQ: UD -> SC                                      -   1
   minus  REQ: UD -> UC (needs WriteCleanFull)               -   1
                                                     total =  16

   covergroup = 4 + 4 + 3 + 16 = 27
```

The 16 cells:

```
   REQ_complete   I->SC  I->UC  I->UD  SC->I  UC->I  UD->I  sc_upgrade
   SNP_resp       SC->I  UC->I  UC->SC UD->I
   SNP_respdata   SC->I  UC->I  UC->SC UD->I  UD->SC
```

`sc_upgrade` is the store to an SC line. On CHI the upgrade completes UC
and the store dirties the line (the silent UC -> UD of CHI-E.b 4.6); the
RTL writes M in one step, so the probe usually sees SC -> UD. One bin
covers either form. SnpRespData from a clean SC/UC line is a real
transition: SnpUnique / SnpShared / SnpClean with RetToSrc=1 return clean
data.

### cg_snoop_decisions: snoop responses (62 bins)

Sampled on each SnpResp / SnpRespData. The opcode is the snoop being
answered; the L1 state is probed in the DUT while the snoop is the S2
request (INVALIDATION / DOWNGRADE reqtype); the response is decoded from
the flit's Resp field; the tx phase is latched when the snoop arrives.

```
   x_decision  =  O x S x R                       5 * 4 * 6  = 120
   pruned (protocol or RTL rules, see below)                 -  97
                                                     total =  23

   x_phase     =  O x Ps                          5 * 4      =  20

   covergroup = 5 + 4 + 6 + 4 + 23 + 20 = 62
```

`x_decision`'s exclusions overlap, so they are easiest checked by what
remains, per opcode and state:

```
                     I       SC              UC              UD
   SnpClean          -       SR_SC, SR_SC_D  SR_SC, SR_SC_D  SR_SC_PD     5
   SnpShared         -       SR_SC, SR_SC_D  SR_SC, SR_SC_D  SR_SC_PD     5
   SnpUnique         SR_I    SR_I, SR_I_D    SR_I, SR_I_D    SR_I_PD      6
   SnpCleanInvalid   SR_I    SR_I            SR_I            SR_I_PD      4
   SnpMakeInvalid    SR_I    SR_I            SR_I            -            3
                                                                         --
                                                                         23
```

The rules that remove the rest:

| `ignore_bins` | Rule |
|---|---|
| `invalidating_cannot_end_shared` | SnpUnique / SnpCleanInvalid / SnpMakeInvalid leave the line I |
| `clean_no_inv` | SnpClean / SnpShared responses ending I are not counted |
| `passdirty_needs_dirty_line` | PassDirty only from UD |
| `clean_data_needs_clean_copy` | clean data (`_D`) only from SC / UC |
| `dirty_must_return_data` | a UD line answers with data |
| `nothing_to_share_from_I` | an I line cannot end SC |
| `mi_no_data` | SnpMakeInvalid never returns data |
| `snpcleaninvalid_discards_rettosrc`, `waived_rettosrc_on_UC_rtl_gap` | SnpCleanInvalid carries RetToSrc = 0, so it never returns clean data (see section 6) |

### cg_tx_lifecycle: completion shapes (11 bins)

Sampled when a transaction retires: on its CompAck, or for writes and
atomics when the write completes.

```
   cp_tx_op              T                                   4
   cp_phase_seq          E   (SEQ_EVICT is illegal_bins)     5
   cp_snoop_seen_during  {clean, raced}                      2
                                                     total = 11
```

`cp_phase_seq` is the shape of the transaction: a read completed clean or
dirty, a dataless one, a write with DBIDResp and Comp apart (split) or as
CompDBIDResp (combined). SEQ_EVICT is `illegal_bins`: this RN-F drops clean
lines silently and never sends Evict. The cross `x_op_seq` (this
transaction's opcode × the previous one's shape) is not compiled in: it
is the only property spanning two transactions, and the Murphi model,
with one outstanding request, cannot target it.

### cg_tx_transient: phase residency (20 bins)

Sampled every cycle a request is outstanding.

```
   x_phase_op  =  P x T                           5 * 4      =  20
   minus  ack_dy for WriteBackFull, AtomicLoad               -   2
   minus  ack_cl for WriteBackFull, AtomicLoad               -   2
   minus  comp for WriteBackFull (CopyBack completes with
          CompDBIDResp, CHI-E.b Table 4-39)                  -   1
   minus  dsend, comp for ReadClean, ReadUnique              -   4
                                                     total =  11

   covergroup = 5 + 4 + 11 = 20
```

The 11 cells: ReadClean and ReadUnique in rsp, ack_cl, ack_dy (6);
WriteBackFull in rsp, dsend (2); AtomicLoad in rsp, dsend, comp (3).

### cg_race_intersections: snoop against an outstanding request (42 bins)

Sampled when a new snoop arrives for the outstanding request's own line
while that request is not idle. A snoop to another line is no race and
has no CHI ordering rule, so it is not counted.

```
   x_race  =  Pr x O x T                          3 * 5 * 4  =  60
   minus  ReadClean / ReadUnique in dsend, comp   2 * 5 * 2  -  20
   minus  WriteBackFull in dsend, comp            2 * 5 * 1  -  10
          (4.11.2 also bars a snoop until the CopyBack data is in)
                                                     total =  30

   covergroup = 3 + 5 + 4 + 30 = 42
```

The 30 cells: every snoop against every op in `rsp` (20), and every snoop
against AtomicLoad in `dsend` and `comp` (10). These are the race bins of
the directed-vs-random comparison.

### cg_req_issuance: L1 state when a request goes out (60 bins)

Sampled when a REQ leaves the DUT (credit returns excluded). The state is
the tracker's per-line state of the request's line.

```
   x_state_op  =  S x Q                           4 * 13     =  52
   minus  WriteBackFull from I, SC, UC                       -   3
   minus  ReadClean / ReadUnique from SC, UC, UD  2 * 3      -   6
                                                     total =  43

   covergroup = 4 + 13 + 43 = 60
```

Every atomic opcode is a real cell from every state: the L1.5 sends each
AMO to Home as a far atomic, whatever it holds. The unit test
`atomic_states` covers all 36 <state, atomic> pairs on its own.

---

## 4. Ignore bins that are hit

An `ignore_bins` removes cells from the denominator; a hit in one is not
an error. These are hit in the 2026-12-10 run (sweep + unit tests):

| Covergroup | `ignore_bins` | Hits | Why |
|---|---|---:|---|
| cg_snoop_decisions | `clean_no_inv` | 4,788 | includes SnpClean / SnpShared to an absent line, answered SnpResp_I: legal CHI, but this rule keeps those cells out of the goals |
| cg_req_issuance | `readc_from_non_I` | 1,925 | this RTL upgrades an SC line with ReadUnique, so ReadUnique from SC is real behaviour; the rule was written for a CleanUnique upgrade |
| cg_l1_transitions | `req_uc_to_higher` | 502 | most likely the silent UC -> UD of a store to a UC line: the line's last CHI event was the completion that filled it UC |
| cg_tx_transient | `reads_have_no_write_phases` | 437 | not analysed |
| cg_snoop_decisions | `passdirty_needs_dirty_line` | 241 | not analysed (probed state not UD while the RN-F still passes dirty data, e.g. with a write-back pending) |
| cg_snoop_decisions | `dirty_must_return_data` | 173 | not analysed (same kind: a UD line whose data left with a write-back) |
| cg_snoop_decisions | `await_ack` (coverpoint) | 122 | not analysed |
| cg_l1_transitions | `req_ud_to_shared` | 115 | not analysed |
| cg_req_issuance | `wb_from_non_UD` | 96 | not analysed |
| cg_req_issuance | `no_ifetch_port` (ReadNoSnp) | 39 | the `ifill` unit test drives instruction fills; the bin dates from before the TB had `do_ifill` |
| cg_l1_transitions | `ud_to_uc_needs_writecleanfull` | 1 | not analysed |

The "not analysed" entries are hits the run produced; whether each is a
tracker or probe artefact or a cell that should be a real bin has not been
checked. They do not affect the 222/222 result, but they are the first
place to look if the model is extended.

---

## 5. Out of scope: illegal and ignored opcodes

`illegal_bins` mark what no RTL source can produce. A hit is a Questa
`** Error`, which the unit-test runner and `run_all_rnf.sh` count as a
failure. None is hit.

| Bins | Reason |
|---|---|
| REQ opcodes MakeUnique, CleanShared, CleanInvalid, ReadOnce, WriteEvictFull, WriteNoSnpFull, WriteUniqueFull, Evict, AtomicStore, WriteCleanFull | no assignment in the design. The REQ sources are `txreq_encoder.v` (reads, WriteNoSnpPtl, atomics), `response_encoder.sv` (WriteBackFull) and a WriteCleanFull arm in `rx_control.sv` whose valid is constant 0 |
| the same ops in `cp_tx_op*` | as above |
| `SEQ_EVICT` | no Evict is sent |

`ignore_bins` on coverpoints: SD in every state coverpoint (MESI),
ReadNoSnp (see section 4), CleanUnique (feature switch), and the CompAck
phases at a snoop (CHI-E.b 4.11.2).

---

## 6. RetToSrc on SnpCleanInvalid

`rx_control.sv` forwards RetToSrc to the L1.5 for SnpUnique, SnpShared and
SnpClean, and passes 0 for SnpCleanInvalid, SnpCleanShared and
SnpMakeInvalid. That matches CHI-E.b Table 4-44, which requires RetToSrc = 0
for those three (the Murphi model cites it and has no RetToSrc=1 form of
SnpCleanInvalid). A clean line therefore answers SnpCleanInvalid
dataless, and the `_D` cells are excluded by
`snpcleaninvalid_discards_rettosrc`. `waived_rettosrc_on_UC_rtl_gap` is a
subset of it, left from when the UC case was thought to be an RTL gap.

---

## 7. Feature switches

With a switch from `../rnf_ip_features.svh` defined, the counts change:

- `RNF_TB_HAS_CLEANUNIQUE`: CleanUnique becomes a bin in `cp_tx_op`,
  `cp_tx_op_resident`, `cp_tx_op_during_snoop` and `cp_req_opcode`, with
  its own exclusions in `x_phase_op`, `x_race` (no write-data phases) and
  `x_state_op` (not from UC / UD; from I it is the race where a snoop took
  the line first).

The other switches change the stimulus (unit tests, Murphi model), not the
covergroups.

---

## 8. Conventions and caveats

- `illegal_bins`: CHI forbids it, or no RTL implements it. A hit fails
  the run. `ignore_bins`: possible in principle but not a goal here. A hit
  is only counted in the report (section 4).
- Confirm a cell is UNCOVERED before pruning it. Pruning a covered cell
  silently deletes real coverage.
- Questa truncates percentages to two decimals rather than rounding
  (13/14 = 92.857 prints as `92.85`), and the error compounds through the
  covergroup means. It matters only for partial results quoted against a
  threshold.
- Questa cannot name cross cells that involve a `default` bin; the summary
  counts are authoritative.
- `coverage_functional.csv` (from `gen_coverage_csv.sh`) is an earlier
  table from October 2026 (for example a 24-bin `cg_l1_transitions`,
  before transitions were tracked per line), not this run.
