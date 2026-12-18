-- Copyright (c) 2026 Customized Parallel Computing (CPC) Group, Tampere University
-- Author: Abdesattar Kalache <abdesattar.kalache@tuni.fi>
--
-- SPDX-License-Identifier: Apache-2.0
--
-- Licensed under the Apache License, Version 2.0 (the "License");
-- you may not use this file except in compliance with the License.
-- You may obtain a copy of the License at:
--
--     http://www.apache.org/licenses/LICENSE-2.0
--
-- Unless required by applicable law or agreed to in writing, software
-- distributed under the License is distributed on an "AS IS" BASIS,
-- WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
-- implied.  See the License for the specific language governing
-- permissions and limitations under the License.
---------------------------------------------------------------------------
-- rnf_fsm.m
--
-- CHI-E RN-F coherence FSM modelled in Murphi.
--
-- This is the dual of tb/testgen/murphi/hnf_fsm_v2.m: the DUT is the
-- single RN-F (CVA6 + L1.5 + rnf_link) and the counterparty (HN-F +
-- remote RN-Fs combined) is modelled as a non-deterministic CHI-legal
-- environment.  In the production verification flow the env is
-- replaced by gem5's SLICC CHI model via the co-sim TB; Murphi's role
-- is to enumerate every RN-F-side state and decision so the vector
-- replay covers the protocol surface.
--
-- Scope (initial):
--   * 1 RN-F (the DUT)
--   * 1 cache line
--   * 1 outstanding TX REQ at a time (MSHR depth = 1)
--   * 1 pending RX snoop at a time
--   * 1 software op queue slot
--
-- What this model checks:
--   * RN-F L1 state always in {I, SC, UC, SD, UD}
--   * Every outstanding TX REQ eventually retires (TX_IDLE again)
--   * Every received snoop eventually generates a SnpResp
--   * CompAck only after a Comp* response that requires it (ExpCompAck=1)
--   * Snoop-response variant matches the (snoop opcode x local state)
--     decision table from CHI-E spec
--
-- Run:
--   rumur rnf_fsm.m --output rnf_fsm.c
--   cc -std=c11 -march=native -mcx16 -O3 -o rnf_fsm rnf_fsm.c -lpthread
--   ./rnf_fsm
---------------------------------------------------------------------------

---------------------------------------------------------------------------
-- RTL features (the testbench's switches are in tb/rnf_ip_features.svh)
---------------------------------------------------------------------------
-- This copy models master's RTL (the NorCAS'26 version): a store to an SC
-- line, CBO.zero and an SC upgrade use ReadUnique (CleanUnique is
-- commented out in txreq_encoder.v), LR is a plain ReadUnique (no CHI
-- exclusives), and a non-cacheable load sends nothing on CHI (the
-- LD_REQUEST nc branch of txreq_encoder.v is empty, the L1.5 waits
-- forever).  rnf-dev sets all three to true.

Const
  RTL_CLEANUNIQUE : false;  -- store upgrade of an SC line -> CleanUnique
  RTL_EXCLUSIVE   : false;  -- LR -> exclusive ReadClean, SC -> exclusive CleanUnique
  RTL_READNOSNP   : false;  -- non-cacheable load -> ReadNoSnp

---------------------------------------------------------------------------
-- Types
---------------------------------------------------------------------------

Type
  -- L1 cache state for the line on this RN-F.  Full CHI-E encoding.
  L1State : Enum{
    L1_I,    -- Invalid
    L1_SC,   -- Shared Clean
    L1_UC,   -- Unique Clean
    -- L1_SD is UNREACHABLE on this RN-F and is kept only for the full
    -- CHI-E encoding; no rule assigns it, so every rule guarded on
    -- L1_SD (Issue_NC_Store_from_SD, Env_Snp_*_RTS_from_SD,
    -- Snp_*_from_SD, the SD arm of IsDirty/IsShared users) is dead and
    -- no vector starts in SD.  The legal ways in are (a) completing a
    -- ReadShared / ReadPreferUnique / MakeReadUnique(Excl) with SD
    -- (Table 4-5) -- the L1.5 issues none of them, and ReadClean /
    -- ReadUnique must not be answered CompData_SD_PD -- and (b) keeping
    -- a snooped UD line as SD with SnpRespData_SD (Table 4-42), which
    -- the RTL never does (Snp_SnpShared_from_dirty / Snp_SnpClean_from_UD
    -- end SC).  The L1.5 is MESI with no SD encoding.  The coverage model
    -- reports SD as ignored (rnf_coverage.sv cp_l1_at_issue).
    L1_SD,   -- Shared Dirty   (unreachable here, see above)
    L1_UD    -- Unique Dirty
  };

  -- CHI REQ opcodes the RN-F can issue (coherent + atomic + non-cacheable).
  TxOp : Enum{
    tx_None,
    tx_ReadClean,     tx_ReadUnique,
    tx_MakeUnique,
    -- Dataless upgrade of a Shared line: txreq_encoder.v emits it for
    -- L15_NOC1_REQTYPE_ST_UPGRADE_REQUEST (store to SC) and, with
    -- Excl=1, for L15_NOC1_REQTYPE_SC_UPGRADE_REQUEST (SC to SC).
    tx_CleanUnique,
    tx_CleanInvalid,
    tx_CleanShared,
    tx_WriteBackFull,
    tx_AtomicLoad,    tx_AtomicStore,
    -- Non-cacheable / non-coherent traffic.  These bypass the L1
    -- entirely (no fill, no state change) but still occupy the TX
    -- MSHR slot on the wire.  ReadNoSnp is emitted by NC-IFILL,
    -- WriteNoSnpPtl by the writethrough path.
    tx_ReadNoSnp,     tx_WriteNoSnpPtl
  };

  -- TX lifecycle.  Each outstanding REQ walks one of these paths:
  --   Read clean : TX_IDLE -> TX_AWAIT_RSP --(CompData)--> TX_AWAIT_COMPACK_CLEAN -> TX_IDLE
  --   Read dirty : TX_IDLE -> TX_AWAIT_RSP --(CompData_PD)--> TX_AWAIT_COMPACK_DIRTY -> TX_IDLE
  --   Atomic     : TX_IDLE -> TX_AWAIT_RSP --(DBIDResp)--> TX_AWAIT_DATA_SEND
  --                                          --(data)--> TX_AWAIT_COMP --(CompData/Comp)--> TX_IDLE
  --   CopyBack   : TX_IDLE -> TX_AWAIT_RSP --(CompDBIDResp)--> TX_AWAIT_DATA_SEND
  --                                          --(CopyBackWrData)--> TX_IDLE
  --   Dataless   : TX_IDLE -> TX_AWAIT_RSP --(Comp)--> TX_AWAIT_COMPACK_CLEAN -> TX_IDLE
  --                            (CleanUnique, MakeUnique, etc.)
  --   Evict      : TX_IDLE -> TX_AWAIT_RSP --(Comp)--> TX_IDLE  (no CompAck)
  --
  -- The CLEAN vs DIRTY phase split encodes what used to be a separate
  -- tx_data_dirty Boolean.  Splitting structurally eliminates the bit
  -- leaking past TX_AWAIT_COMPACK into unrelated states and shrinks
  -- the reachable space significantly.
  TxPhase : Enum{
    TX_IDLE,
    TX_AWAIT_RSP,            -- REQ on wire, awaiting first response flit
    TX_AWAIT_DATA_SEND,      -- DBIDResp received, owe write-data beats
    TX_AWAIT_COMP,           -- data sent, awaiting Comp
    TX_AWAIT_COMPACK_CLEAN,  -- CompData/Comp received with clean data
    TX_AWAIT_COMPACK_DIRTY   -- CompData received with dirty (PD) data
  };

  -- Snoop opcodes the environment can issue.
  RxSnp : Enum{
    rx_None,
    rx_SnpClean,
    rx_SnpUnique,
    rx_SnpMakeInvalid,
    rx_SnpCleanInvalid,
    rx_SnpShared
  };

  -- Software op queue.  The driver (CVA6 in real life) requests a
  -- specific REQ; the RN-F dispatches it when L1 state + outstanding
  -- TX slot allow.  Modelled as a single-slot queue.
  SwSlot : Enum{
    sw_None,
    sw_ReadClean,    sw_ReadUnique,
    sw_MakeUnique,
    sw_CleanInvalid,
    sw_CleanShared,
    sw_CBO_Zero,      -- cbo.zero: block-init STORE, not a read
    sw_AtomicLoad,    sw_AtomicStore,
    -- Non-cacheable data-path ops (IFILL-NC / writethrough).  Fire from
    -- any L1 state, do not modify L1 state, bypass coherence.
    sw_NC_Load,      sw_NC_Store,
    -- Reservation-based RISC-V atomics.  LR sets the RN-F's reservation
    -- flag; SC commits the store iff the reservation is still valid
    -- (broken by any snoop / coherence event on the line).
    sw_LR,           sw_SC,
    -- Set-conflict eviction pressure: models N loads to distinct lines
    -- mapping to the SAME cache set as the target.  In the real
    -- L1.5 (128 sets, 4-way LRU), N=WAY_COUNT distinct-tag hits force
    -- the target's way out of the set.  Modelled here as an atomic
    -- displacement of the target line:
    --   * UD  → CHI WriteBackFull → I  (dirty writeback)
    --   * SD  → silent drop → I         (SD is not a legal WriteBackFull
    --                                    source per CHI E.b §4.2.2;
    --                                    real RN-F silently drops)
    --   * UC/SC → silent drop → I       (clean silent eviction)
    --   * I   → no-op (drain)
    sw_SetConflict
  };

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------

Var
  l1             : L1State;
  tx_op          : TxOp;
  tx_phase       : TxPhase;
  tx_expcompack  : Boolean;
  -- Excl bit of the outstanding REQ: the LR miss (exclusive ReadClean)
  -- and the SC upgrade (exclusive CleanUnique).  Same flits as the
  -- plain load / store requests, so without it those states merge.
  tx_excl        : Boolean;
  -- A ReadClean answered CompData_UC (Env_CompData_UC_for_ReadClean):
  -- the line fills UC instead of SC at the CompAck.  Set only in
  -- TX_AWAIT_COMPACK_CLEAN of a ReadClean.
  tx_uc          : Boolean;

  rx_snp         : RxSnp;
  rx_resp_owed   : Boolean;
  -- RetToSrc on the pending snoop.  The snoopee returns data on a
  -- CLEAN line only when this is set, which is what distinguishes
  -- SnpRespData_I / _SC (SR_*_D) from the dataless SnpResp_* forms.
  -- Without this coordinate BFS cannot aim at those 24 x_decision
  -- cells; they were reachable only by luck.
  rx_rettosrc    : Boolean;

  sw_queue       : SwSlot;

  -- LR reservation flag.  Set by sw_LR (Issue_LR_hit / on LR fill);
  -- cleared by any snoop, any hart store to the line, or SC completion.
  lr_valid       : Boolean;

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

Function IsUnique(s : L1State) : Boolean;
Begin
  Return s = L1_UC | s = L1_UD;
End;

Function IsShared(s : L1State) : Boolean;
Begin
  Return s = L1_SC | s = L1_SD;
End;

Function IsDirty(s : L1State) : Boolean;
Begin
  Return s = L1_UD | s = L1_SD;
End;

---------------------------------------------------------------------------
-- Initial state
---------------------------------------------------------------------------

Startstate "init"
Begin
  l1            := L1_I;
  tx_op         := tx_None;
  tx_phase      := TX_IDLE;
  tx_expcompack := false;
  tx_excl       := false;
  tx_uc         := false;
  rx_snp        := rx_None;
  rx_resp_owed  := false;
  rx_rettosrc   := false;
  sw_queue      := sw_None;
  lr_valid      := false;
End;

---------------------------------------------------------------------------
-- (1) Software-driven request injection
--
-- Software (CVA6) enqueues a memory op; one slot, fires only when
-- empty.  The model can pick any sw_* opcode at any time -- this is
-- the workload-side non-determinism.
---------------------------------------------------------------------------

-- Event-alphabet restriction.  The full SwSlot enum is kept (every
-- downstream Issue_/SW_drain_ rule still references its members) and
-- SW_enqueue admits the members selected below.
--
-- Atomics / LR / SC / the non-cacheable path were previously excluded
-- because "their failures swamp the coherence protocol we are actually
-- measuring".  That was true against a TB that wedged on illegal
-- CopyBack write completions and whose MEM_ORACLE could not tell a lost
-- store from a refill; with those fixed the prefix-shared sweep runs
-- 147/147 clean, so the swamping rationale no longer holds.  They are
-- re-admitted here because cg_req_issuance sits at 11/71 bins
-- (cp_req_opcode 23.07%) purely for want of stimulus: ReadNoSnp,
-- WriteNoSnpPtl and the AtomicLoad/AtomicSwap opcodes have no other
-- source in this model.
--
-- Still deliberately excluded (do NOT flip without new evidence):
--   sw_MakeUnique, sw_CBO_Zero -- exact duplicates of sw_ReadUnique on
--     this RTL (see the note below); they triple the event count for
--     one behaviour.
--   sw_AtomicStore -- no RTL path emits a CHI AtomicStore opcode; the
--     L1.5 turns every AMO into AtomicLoad/AtomicSwap.  Dropped in
--     1f20be1 for exactly this reason.
--   (sw_SetConflict was in this list; enabled 2026-08-13 -- it is the
--     only source of eviction-driven WriteBackFull, so excluding it left
--     both generators blind to the replacement path.)
Function SwOpEnabled(op : SwSlot) : Boolean;
Begin
  Switch op
    Case sw_ReadClean:    Return true;
    Case sw_ReadUnique:   Return true;
    -- sw_MakeUnique and sw_CBO_Zero are DISABLED as exact duplicates:
    -- the TB dispatches all three of ReadUnique / MakeUnique / CBO_Zero
    -- to a PCX_REQTYPE_STORE, and the L1.5 emits ReadUnique (0x07) for
    -- every one of them (CHIE_MAKEUNIQUE is unemittable; do_cbo_zero
    -- carries no ASI tag or sideband bit).  Verified with +CMO_PROBE:
    -- cbo.zero and store on cold lines both produce TXREQ 0x07.  Keeping
    -- them tripled the events reaching one behaviour and inflated the
    -- vector count without adding protocol surface.
    Case sw_MakeUnique:   Return false;
    Case sw_CleanInvalid: Return true;
    Case sw_CleanShared:  Return true;
    Case sw_CBO_Zero:     Return false;
    -- Re-admitted: the only stimulus source for AtomicLoad/AtomicSwap
    -- (0x30-0x38), ReadNoSnp (0x04) and WriteNoSnpPtl (0x1c).
    Case sw_AtomicLoad:   Return true;
    Case sw_NC_Load:      Return RTL_READNOSNP;
    Case sw_NC_Store:     Return true;
    Case sw_LR:           Return true;
    Case sw_SC:           Return true;
    -- Capacity-eviction pressure: N loads to distinct lines mapping to
    -- the target's cache set.  The ONLY source of eviction-driven
    -- WriteBackFull in either generator -- without it the directed set
    -- and the constrained-random baseline share a blind spot on the
    -- entire replacement path, which would go unstated in a comparison
    -- of the two.
    Case sw_SetConflict:  Return true;
    Else                  Return false;   -- sw_AtomicStore
  EndSwitch;
End;

-- RetToSrc injection switch.  Guards the 15 Env_Snp_*_RTS_from_*
-- rules (the only ones whose guard names an L1 state).  With this
-- false the snoop alphabet keeps its five opcodes but always carries
-- RetToSrc=0, so the SR_*_D clean-data-return responses drop out of
-- the reachable set.  Enabled: the SR_*_D clean-data-return responses
-- are part of the target set.
Function RtsEnabled() : Boolean;
Begin
  Return true;
End;

-- Snoop / completion ordering at Home (CHI-E.b 4.11.2).  Home must not
-- send a snoop to the line between sending a completion and receiving
-- the CompAck (reads, dataless) or the WriteData (CopyBack): in this
-- model the TX_AWAIT_COMPACK_* phases and a WriteBackFull's
-- TX_AWAIT_DATA_SEND (entered on CompDBIDResp).  A snoop may still
-- cross the RN-F's request -- arrive while it is pending, before any
-- completion (5.6.1) -- which is TX_AWAIT_RSP, and for atomics and
-- NC writes the DBIDResp / write-data phases (their completion comes
-- last).  The dual rule -- no completion while a snoop is pending --
-- is the `rx_snp = rx_None` guard on every completion rule below.
Function SnpInjectLegal() : Boolean;
Begin
  Return !(tx_phase = TX_AWAIT_COMPACK_CLEAN |
           tx_phase = TX_AWAIT_COMPACK_DIRTY |
           (tx_op = tx_WriteBackFull & tx_phase = TX_AWAIT_DATA_SEND));
End;

Ruleset op : SwSlot Do
  Rule "SW_enqueue"
    sw_queue = sw_None & op != sw_None & SwOpEnabled(op)
  ==>
  Begin
    sw_queue := op;
  End;
EndRuleset;

---------------------------------------------------------------------------
-- (2) RN-F dispatches sw_queue into a TX REQ when L1 state + outstanding
-- slot allow.  Preconditions follow CHI E.b legal-issue rules for the
-- requester's local cache state (sec 2.4.1).
---------------------------------------------------------------------------

-- ReadClean: I-state only (otherwise it's a local hit, drained
-- silently by sw_drain_local_hit below).
Rule "Issue_ReadClean"
  sw_queue = sw_ReadClean & l1 = L1_I & tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  tx_op := tx_ReadClean; tx_phase := TX_AWAIT_RSP;
  tx_expcompack := true;
  sw_queue := sw_None;
End;

-- Split per L1 state, and RELAXED to allow SC.  The guard was
-- l1 = L1_I only, so the model could not express upgrading a
-- SHARED line to unique -- it forbade SC -> UC entirely, which
-- the RTL performs and the random baseline reached.  A store to
-- a shared line legitimately issues ReadUnique.  Model fidelity
-- bug, not a stimulus gap.
-- cbo.zero is a block-initialising STORE.  It used to be smuggled
-- through SW_enqueue_ReadClean's dispatch rotation in the TB, so the
-- model tracked a READ (LD MSHR slot) while the DUT issued a STORE
-- (ST slot).  The resource accounting diverged immediately and the
-- generator produced vectors that deadlock the L1.5.  Modelled
-- explicitly here: ReadUnique-shaped, because that is what
-- txreq_encoder actually emits for it.
Rule "Issue_CBO_Zero_from_I"
  sw_queue = sw_CBO_Zero & l1 = L1_I & tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  tx_op := tx_ReadUnique; tx_phase := TX_AWAIT_RSP;
  tx_expcompack := true;
  sw_queue := sw_None;
End;

-- From SC the store is an upgrade: CleanUnique, as for sw_ReadUnique
-- (ReadUnique without RTL_CLEANUNIQUE).
Rule "Issue_CBO_Zero_from_SC"
  sw_queue = sw_CBO_Zero & l1 = L1_SC & tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  If RTL_CLEANUNIQUE Then tx_op := tx_CleanUnique; Else tx_op := tx_ReadUnique; Endif;
  tx_phase := TX_AWAIT_RSP;
  tx_expcompack := true;
  sw_queue := sw_None;
End;

Rule "Issue_ReadUnique_from_I"
  sw_queue = sw_ReadUnique & l1 = L1_I & tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  tx_op := tx_ReadUnique;
  tx_phase := TX_AWAIT_RSP;
  tx_expcompack := true;
  sw_queue := sw_None;
End;

-- Store to a Shared line.  This was a ReadUnique; the RTL now upgrades
-- with a dataless CleanUnique (txreq_encoder.v, ST_UPGRADE_REQUEST ->
-- CHIE_CLEANUNIQUE, ExpCompAck=1).  A store MISS (l1 = I) is still a
-- ReadUnique (ST_FILL_REQUEST), see Issue_ReadUnique_from_I.
-- CHI-E.b Table 4-38: CleanUnique from SC completes with Comp_UC and
-- ends UC; Send_CompAck_after_clean applies the end state, including
-- the case where a snoop took the line while the request was pending.
-- Without RTL_CLEANUNIQUE (master) the upgrade is a ReadUnique
-- (txreq_encoder.v sends ReadUnique for ST_UPGRADE_REQUEST too).
Rule "Issue_CleanUnique_from_SC"
  sw_queue = sw_ReadUnique & l1 = L1_SC & tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  If RTL_CLEANUNIQUE Then tx_op := tx_CleanUnique; Else tx_op := tx_ReadUnique; Endif;
  tx_phase := TX_AWAIT_RSP;
  tx_expcompack := true;
  sw_queue := sw_None;
End;

-- Split per L1 state, and RELAXED to allow SC.  The guard was
-- l1 = L1_I only, so the model could not express upgrading a
-- SHARED line to unique -- it forbade SC -> UC entirely, which
-- the RTL performs and the random baseline reached.  A store to
-- a shared line legitimately issues MakeUnique.  Model fidelity
-- bug, not a stimulus gap.
Rule "Issue_MakeUnique_from_I"
  sw_queue = sw_MakeUnique & l1 = L1_I & tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  -- CHIE_MAKEUNIQUE is assigned nowhere in the RTL (no msg_type_chi /
  -- msg_txreq_opcode site in any of the 32 L1.5 files); the upgrade is
  -- served by re-issuing ReadUnique, observed as TXREQ 0x07 on a store
  -- to a non-unique line.  tx_MakeUnique was fiction.
  tx_op := tx_ReadUnique; tx_phase := TX_AWAIT_RSP;
  tx_expcompack := true;
  sw_queue := sw_None;
End;

Rule "Issue_MakeUnique_from_SC"
  sw_queue = sw_MakeUnique & l1 = L1_SC & tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  -- CHIE_MAKEUNIQUE is assigned nowhere in the RTL.  The TB dispatches
  -- sw_MakeUnique as a store, which on a Shared line is a CleanUnique
  -- upgrade (see Issue_CleanUnique_from_SC).
  If RTL_CLEANUNIQUE Then tx_op := tx_CleanUnique; Else tx_op := tx_ReadUnique; Endif;
  tx_phase := TX_AWAIT_RSP;
  tx_expcompack := true;
  sw_queue := sw_None;
End;

-- CMOs (cbo.flush / cbo.inval) do NOT map to CHI CleanShared /
-- CleanInvalid on this DUT.  Every TXREQ opcode the L1.5 can emit is
-- enumerated by the msg_type_chi / msg_txreq_opcode assignments in
-- txreq_encoder.v and response_encoder.sv:
--
--   ReadClean  ReadNoSnp  ReadUnique  WriteNoSnpPtl  Atomic*
--   WriteBackFull / WriteBackPtl   (response_encoder.sv NOC3 path)
--
-- CleanShared and CleanInvalid appear nowhere; CleanUnique is present
-- but commented out (txreq_encoder.v:551).  A CMO on a DIRTY line is
-- serviced by the NOC3 writeback path as WriteBackFull with
-- msg_expcompack = 0 -- a copyback write (DBIDResp -> data -> Comp),
-- not a dataless CMO retired by Comp+CompAck.  A CMO on a clean or
-- invalid line emits no TXREQ at all: traced on
-- hub_I_AWAIT_RSP_CleanShared_Q_CleanShared, where two do_cbo_flush
-- produce zero requests beyond the unrelated ReadUnique.
--
-- Modelling these as tx_CleanShared / tx_CleanInvalid made every
-- vector containing them expect a transaction the DUT cannot issue.


-- Clean or invalid line: no CHI traffic, line ends Invalid.
Rule "SW_drain_CleanInvalid"
  sw_queue = sw_CleanInvalid & tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  -- cbo.inval is a pure CORE-side L1D self-invalidate.  The predecoder
  -- maps PCX_REQTYPE_LOAD + invalidate_cacheline to
  -- L15_REQTYPE_DCACHE_SELF_INVALIDATION, whose handler sets only
  -- WMT_DEMAP_TAGCHECK_WAY_IF_MES + CPX_GEN_DCACHE_INVALIDATION: no
  -- MESI read or write, no dcache op, no NOC1/NOC3 request.  The L1.5
  -- line -- including dirty data -- is untouched in every state, so
  -- l1 does NOT change here.  (Despite the name, this is the CMO that
  -- does NOT invalidate the L1.5; cbo.flush is the one that does.)
  sw_queue := sw_None;
End;

-- cbo.flush.  Same story as CleanInvalid above: dirty -> WriteBackFull,
-- otherwise silent.  Note the line still ends Invalid on the dirty
-- path -- WriteBackFull evicts, it does not retain a clean copy, so
-- this DUT cannot express CleanShared's "write back but keep it".
Rule "Issue_CleanShared_dirty"
  sw_queue = sw_CleanShared & IsDirty(l1) &
  tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  tx_op := tx_WriteBackFull; tx_phase := TX_AWAIT_RSP;
  tx_expcompack := false;
  sw_queue := sw_None;
  lr_valid := false;
End;

-- Clean line: no CHI traffic, but the line STILL goes Invalid.
-- L15_REQTYPE_LINE_FLUSH applies
-- L15_S3_MESI_INVALIDATE_FLUSH_WAY_IF_MES on every valid state, not
-- just M.  Verified with +CMO_PROBE: a load fills to UC
-- (tagcheck_state_s2=2), cbo.flush emits no TXREQ, and the following
-- load MISSES with a fresh ReadClean -- so the line was dropped.
Rule "SW_drain_CleanShared_clean"
  sw_queue = sw_CleanShared & !IsDirty(l1) &
  tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  l1 := L1_I;
  lr_valid := false;
  sw_queue := sw_None;
End;

-- Atomics: any L1 state (HN-F performs the RMW; RN-F doesn't cache result).
Rule "Issue_AtomicLoad"
  sw_queue = sw_AtomicLoad & tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  tx_op := tx_AtomicLoad; tx_phase := TX_AWAIT_RSP;
  tx_expcompack := false;
  sw_queue := sw_None;
End;

Rule "Issue_AtomicStore"
  sw_queue = sw_AtomicStore & tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  tx_op := tx_AtomicStore; tx_phase := TX_AWAIT_RSP;
  tx_expcompack := false;
  sw_queue := sw_None;
End;

-- Non-cacheable LOAD (IFILL-NC or NC data-side LD).  L1 state is not
-- touched — the read bypasses the local cache and the response bytes
-- go straight back to the LSU / IFU without any allocation.
Rule "Issue_NC_Load"
  sw_queue = sw_NC_Load & tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  tx_op := tx_ReadNoSnp; tx_phase := TX_AWAIT_RSP;
  tx_expcompack := false;
  sw_queue := sw_None;
End;

-- Non-cacheable STORE (writethrough).  Follows the write lifecycle
-- (DBIDResp → send data → Comp) but does not install / mutate any
-- cached line.
-- NC_Store issuance split PER L1 STATE.  The guard placed no
-- constraint on l1, so BFS reached the pair only when the walk
-- happened to sit in UC/UD with an NC_Store queued -- it never did,
-- leaving x_state_op <UC,WriteNoSnpPtl> and <UD,WriteNoSnpPtl>
-- untargeted while the random baseline hit both.  One rule per
-- state makes each an explicit BFS edge.
Rule "Issue_NC_Store_from_I"
  sw_queue = sw_NC_Store & tx_phase = TX_IDLE & rx_snp = rx_None & l1 = L1_I
==>
Begin
  tx_op := tx_WriteNoSnpPtl; tx_phase := TX_AWAIT_RSP;
  tx_expcompack := false;
  sw_queue := sw_None;
End;

Rule "Issue_NC_Store_from_SC"
  sw_queue = sw_NC_Store & tx_phase = TX_IDLE & rx_snp = rx_None & l1 = L1_SC
==>
Begin
  tx_op := tx_WriteNoSnpPtl; tx_phase := TX_AWAIT_RSP;
  tx_expcompack := false;
  sw_queue := sw_None;
End;

Rule "Issue_NC_Store_from_UC"
  sw_queue = sw_NC_Store & tx_phase = TX_IDLE & rx_snp = rx_None & l1 = L1_UC
==>
Begin
  tx_op := tx_WriteNoSnpPtl; tx_phase := TX_AWAIT_RSP;
  tx_expcompack := false;
  sw_queue := sw_None;
End;

Rule "Issue_NC_Store_from_SD"
  sw_queue = sw_NC_Store & tx_phase = TX_IDLE & rx_snp = rx_None & l1 = L1_SD
==>
Begin
  tx_op := tx_WriteNoSnpPtl; tx_phase := TX_AWAIT_RSP;
  tx_expcompack := false;
  sw_queue := sw_None;
End;

Rule "Issue_NC_Store_from_UD"
  sw_queue = sw_NC_Store & tx_phase = TX_IDLE & rx_snp = rx_None & l1 = L1_UD
==>
Begin
  tx_op := tx_WriteNoSnpPtl; tx_phase := TX_AWAIT_RSP;
  tx_expcompack := false;
  sw_queue := sw_None;
End;

-- LR miss: emits Read-shape CHI REQ AND sets the reservation flag
-- when the fill completes.  For simplicity the reservation is set at
-- issue-time; snoop rules later invalidate it before SC can commit.
-- The L1.5 RTL emits an exclusive CHI ReadClean (Excl=1) for
-- L15_NOC1_REQTYPE_LR_REQUEST (txreq_encoder.v, LR_REQUEST case).
-- This used to be ReadUnique; the line now fills Shared, so the SC
-- that follows needs an exclusive CleanUnique (Issue_SC_upgrade).
-- The flit shape (ReadClean -> CompData -> CompAck) is that of a plain
-- load miss; tx_excl records the Excl bit.
-- Without RTL_EXCLUSIVE (master) the LR is a plain ReadUnique
-- (txreq_encoder.v, LR_REQUEST), so the line fills Unique.
Rule "Issue_LR_miss"
  sw_queue = sw_LR & l1 = L1_I & tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  If RTL_EXCLUSIVE Then tx_op := tx_ReadClean; Else tx_op := tx_ReadUnique; Endif;
  tx_phase := TX_AWAIT_RSP;
  tx_excl := RTL_EXCLUSIVE;
  tx_expcompack := true;
  lr_valid := true;
  sw_queue := sw_None;
End;

-- LR hit: no CHI activity, but the reservation is (re)armed.
Rule "Issue_LR_hit"
  sw_queue = sw_LR & l1 != L1_I & tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  lr_valid := true;
  sw_queue := sw_None;
End;

-- SC success (local unique): line writable, reservation valid.
-- Commit locally with no CHI, promote UC->UD, then release
-- reservation.
Rule "Issue_SC_local"
  sw_queue = sw_SC & lr_valid & IsUnique(l1) &
  tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  If l1 = L1_UC Then l1 := L1_UD; End;
  lr_valid := false;
  sw_queue := sw_None;
End;

-- SC upgrade: cached shared, reservation valid.  Needs upgrade to
-- unique before the store commits: an exclusive CleanUnique
-- (txreq_encoder.v, SC_UPGRADE_REQUEST, Excl=1).  Reservation is
-- cleared unconditionally at issue since the intervening tx window is
-- where races kill it in real HW.  From SD, Table 4-38 ends in UD.
-- tx_excl marks it apart from a plain store's (non-exclusive)
-- CleanUnique, which otherwise has the same state.
-- Without RTL_EXCLUSIVE / RTL_CLEANUNIQUE (master) it is a plain
-- ReadUnique.
Rule "Issue_SC_upgrade"
  sw_queue = sw_SC & lr_valid & IsShared(l1) &
  tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  If RTL_EXCLUSIVE | RTL_CLEANUNIQUE Then tx_op := tx_CleanUnique; Else tx_op := tx_ReadUnique; Endif;
  tx_phase := TX_AWAIT_RSP;
  tx_expcompack := true;
  tx_excl := RTL_EXCLUSIVE;
  lr_valid := false;
  sw_queue := sw_None;
End;

-- SC miss with reservation still nominally valid (rare — LR should
-- have installed the line, but eviction between LR and SC leaves I).
-- Model as SC-fail drain rather than opening a fresh fill transaction.
Rule "Issue_SC_miss"
  sw_queue = sw_SC & lr_valid & l1 = L1_I &
  tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  lr_valid := false;
  sw_queue := sw_None;
End;

-- SC fail: no reservation held.  Silent drain, SC returns failure to
-- the hart, no CHI activity.
Rule "SW_drain_SC_fail"
  sw_queue = sw_SC & !lr_valid
==>
Begin
  sw_queue := sw_None;
End;

-- Drain sw_queue when the requested op can't legally fire from the
-- current L1 state (CHI E.b sec 2.4.1).  Software stalls would
-- otherwise deadlock the model; in practice the RN-F's coherence
-- logic silently drops infeasible ops (e.g. CleanUnique on an
-- invalid line == no-op).
Rule "SW_local_hit_drain_ReadClean"
  sw_queue = sw_ReadClean & l1 != L1_I
==>
Begin
  sw_queue := sw_None;
End;

Rule "SW_local_hit_drain_ReadUnique"
  sw_queue = sw_ReadUnique & IsUnique(l1)
==>
Begin
  sw_queue := sw_None;
End;

Rule "SW_drain_MakeUnique_when_not_I"
  sw_queue = sw_MakeUnique & l1 != L1_I
==>
Begin
  sw_queue := sw_None;
End;

-- ── Set-conflict eviction ───────────────────────────────────────────
-- Models N loads to distinct lines mapping to the target's cache set.
-- Result depends on the target line's current state.

-- Dirty (UD / SD) target: displaced by LRU → dirty writeback via CHI
-- WriteBackFull, which CHI-E.b Table 4-16 permits from UD and SD.
-- Reuses the WB TX lifecycle: CompDBIDResp, then Send_WriteData drops
-- the line to I.
Rule "Issue_SetConflict_dirty"
  sw_queue = sw_SetConflict & IsDirty(l1) &
  tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  tx_op := tx_WriteBackFull; tx_phase := TX_AWAIT_RSP;
  tx_expcompack := false;
  sw_queue := sw_None;
  -- Any pending LR reservation on the line dies with the eviction.
  lr_valid := false;
End;

-- Clean target: silent eviction, no CHI traffic, line → I.  Only UC
-- and SC may be dropped silently (CHI-E.b Table 4-32); a silent SD
-- drop would lose dirty data, so SD takes Issue_SetConflict_dirty.
Rule "SW_drain_SetConflict_clean"
  sw_queue = sw_SetConflict &
  (l1 = L1_UC | l1 = L1_SC) &
  tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  l1 := L1_I;
  lr_valid := false;
  sw_queue := sw_None;
End;

-- I target: nothing to evict.
Rule "SW_drain_SetConflict_when_I"
  sw_queue = sw_SetConflict & l1 = L1_I
==>
Begin
  sw_queue := sw_None;
End;

-- Local store-hit promotes UC -> UD without any REQ.
Rule "StoreHit_UC_to_UD"
  l1 = L1_UC & sw_queue = sw_None & tx_phase = TX_IDLE & rx_snp = rx_None
==>
Begin
  l1 := L1_UD;
End;

---------------------------------------------------------------------------
-- (3) Environment-side responses (non-deterministic, CHI-legal).
-- The environment can pick any valid response flit for the outstanding
-- TX REQ at any time.  This is the worst-case adversary view.
---------------------------------------------------------------------------

-- ── Read-shape: CompData with clean ────────────────────────────────
Rule "Env_CompData_clean"
  tx_phase = TX_AWAIT_RSP &
  (tx_op = tx_ReadClean | tx_op = tx_ReadUnique) &
  rx_snp = rx_None
==>
Begin
  tx_phase := TX_AWAIT_COMPACK_CLEAN;
End;

-- ── Read-shape: CompData_UC for a ReadClean ────────────────────────
-- CHI-E.b Table 4-5: a ReadClean may end UC or SC.  Env_CompData_clean
-- answers it SC (the TB sends CompData_SC); this is the UC answer, the
-- only way a load (rather than a store's ReadUnique) fills a line UC.
-- Without it every UC line in the model came from a ReadUnique, which
-- master's L1.5 installs as M (rx_control.sv, CHIE_COMP_RESP_UC), so
-- no master vector reached a real UC line.
Rule "Env_CompData_UC_for_ReadClean"
  tx_phase = TX_AWAIT_RSP &
  tx_op = tx_ReadClean &
  rx_snp = rx_None
==>
Begin
  tx_phase := TX_AWAIT_COMPACK_CLEAN;
  tx_uc := true;
End;

-- ── Read-shape: CompData with dirty (PD attribute on the wire) ────
-- ReadUnique only: CHI-E.b Table 4-5 permits only UC / SC at the end
-- of a ReadClean, so Home cannot pass it dirty data (CompData_SD_PD).
Rule "Env_CompData_dirty"
  tx_phase = TX_AWAIT_RSP &
  tx_op = tx_ReadUnique &
  rx_snp = rx_None
==>
Begin
  tx_phase := TX_AWAIT_COMPACK_DIRTY;
End;

-- (Env_Comp_dataless removed: its only producer was tx_MakeUnique,
--  which the RTL cannot emit.)

-- ── Dataless: Comp_UC completes a CleanUnique ───────────────────────
-- CHI-E.b Table 4-38: CleanUnique always completes with Comp_UC and
-- ExpCompAck=1, so it enters the same CompAck phase as a clean read
-- (no data, never the DIRTY phase).  A snoop may have crossed the
-- request in TX_AWAIT_RSP and changed l1 before this fires; the end
-- state is chosen at CompAck from whatever l1 is by then.
-- The TB answers TXREQ 0x0b with Comp_UC (rnf_ip_tb.sv opcode dispatch).
Rule "Env_Comp_UC_for_CleanUnique"
  tx_phase = TX_AWAIT_RSP & tx_op = tx_CleanUnique &
  rx_snp = rx_None
==>
Begin
  tx_phase := TX_AWAIT_COMPACK_CLEAN;
End;


-- ── DBIDResp (atomics): operand data next, completion after it ─────
-- Not a completion, so it may be sent while a snoop is pending.
-- A CopyBack (WriteBackFull) is NOT completed this way: the split
-- DBIDResp + Comp shape is legal only for WriteUnique / WriteNoSnp /
-- atomics, so WriteBackFull takes CompDBIDResp below (the TB forces
-- CompDBIDResp for CopyBack anyway).
Rule "Env_DBIDResp_for_Write"
  tx_phase = TX_AWAIT_RSP &
  (tx_op = tx_AtomicLoad | tx_op = tx_AtomicStore)
==>
Begin
  tx_phase := TX_AWAIT_DATA_SEND;
End;

-- ── CompDBIDResp (combined) for write paths ─────────────────────────
Rule "Env_CompDBIDResp_for_Write"
  tx_phase = TX_AWAIT_RSP &
  tx_op = tx_WriteBackFull &
  rx_snp = rx_None
==>
Begin
  -- CompDBIDResp is the completion: the CopyBackWrData that follows
  -- (Send_WriteData) retires the transaction, with no trailing Comp.
  -- Until it is sent Home may not snoop the line (SnpInjectLegal).
  tx_phase := TX_AWAIT_DATA_SEND;
End;

-- ── Atomic: CompData (returns old value for AtomicLoad/Swap) ────────
Rule "Env_CompData_for_AtomicLoad"
  tx_phase = TX_AWAIT_COMP & tx_op = tx_AtomicLoad &
  rx_snp = rx_None
==>
Begin
  -- AtomicLoad terminates with CompData (no CompAck).
  tx_op := tx_None; tx_phase := TX_IDLE;
  tx_expcompack := false;
End;

-- ── Atomic: Comp (AtomicStore) ─────────────────────────────────────
Rule "Env_Comp_for_AtomicStore"
  tx_phase = TX_AWAIT_COMP & tx_op = tx_AtomicStore &
  rx_snp = rx_None
==>
Begin
  tx_op := tx_None; tx_phase := TX_IDLE;
  tx_expcompack := false;
End;

-- (Env_Comp_for_WriteBack removed: a CopyBack is completed by the
--  CompDBIDResp alone, and Send_WriteData retires it.  WriteCleanFull
--  is not modelled: its RTL path is gated by wrcl_valid_r, which
--  rx_control.sv assigns 1'b0 and never sets.)

-- ── NC-Load: single CompData response, no CompAck, no cache install ─
Rule "Env_CompData_for_NC_Load"
  tx_phase = TX_AWAIT_RSP & tx_op = tx_ReadNoSnp &
  rx_snp = rx_None
==>
Begin
  -- ReadNoSnp returns CompData directly and retires.  No CompAck,
  -- no L1 state change.
  tx_op := tx_None; tx_phase := TX_IDLE;
  tx_expcompack := false;
End;

-- ── NC-Store: DBIDResp → send data → Comp lifecycle ────────────────
Rule "Env_DBIDResp_for_NC_Store"
  tx_phase = TX_AWAIT_RSP & tx_op = tx_WriteNoSnpPtl
==>
Begin
  tx_phase := TX_AWAIT_DATA_SEND;
End;

Rule "Env_Comp_for_NC_Store"
  tx_phase = TX_AWAIT_COMP & tx_op = tx_WriteNoSnpPtl &
  rx_snp = rx_None
==>
Begin
  -- Non-cacheable, no L1 change.
  tx_op := tx_None; tx_phase := TX_IDLE;
  tx_expcompack := false;
End;

---------------------------------------------------------------------------
-- (4) RN-F sends write data (after DBIDResp); covers writes + atomics
---------------------------------------------------------------------------

Rule "Send_WriteData"
  tx_phase = TX_AWAIT_DATA_SEND
==>
Begin
  If tx_op = tx_WriteBackFull Then
    -- CopyBackWrData after CompDBIDResp ends the WriteBackFull; the line
    -- is gone (I).  A snoop that crossed the request earlier already
    -- set the state the WriteData reports (4.11.1).
    l1 := L1_I;
    tx_op := tx_None; tx_phase := TX_IDLE;
    tx_expcompack := false;
  Else
    tx_phase := TX_AWAIT_COMP;
  End;
End;

---------------------------------------------------------------------------
-- (5) RN-F sends CompAck; closes the TX lifecycle for ExpCompAck ops.
-- Picks post-CompAck L1 state based on tx_op + tx_data_dirty.
---------------------------------------------------------------------------

-- Two CompAck rules, one per phase variant.  The rule name encodes
-- whether the line received dirty data so downstream tooling can
-- distinguish UC vs UD / SC vs SD post-state without an extra
-- Boolean in the state vector.
Rule "Send_CompAck_after_clean"
  tx_phase = TX_AWAIT_COMPACK_CLEAN & tx_expcompack
==>
Begin
  Switch tx_op
    Case tx_ReadClean :
      If tx_uc Then l1 := L1_UC; Else l1 := L1_SC; Endif;
    Case tx_ReadUnique :   l1 := L1_UC;
    -- CHI-E.b Table 4-38, by the state the line is in at completion:
    --   SC -> UC, SD -> UD (permission upgrade, data already held)
    --   I  -> UCE: a snoop invalidated the line while the CleanUnique
    --         was pending, so the requester gets Unique permission but
    --         no data.  This model (and the MESI L1.5) has no UCE; a
    --         UCE line may be dropped silently, so the line stays I.
    --         The RTL's handling of this race is the point of targeting
    --         it: it must not install the stale line as M.
    Case tx_CleanUnique :
      If l1 = L1_SC Then
        l1 := L1_UC;
      Elsif l1 = L1_SD Then
        l1 := L1_UD;
      End;
  EndSwitch;
  tx_op := tx_None; tx_phase := TX_IDLE;
  tx_expcompack := false; tx_excl := false; tx_uc := false;
End;

Rule "Send_CompAck_after_dirty"
  tx_phase = TX_AWAIT_COMPACK_DIRTY & tx_expcompack
==>
Begin
  -- DIRTY phase is only reachable for ReadUnique (Env_CompData_dirty).
  l1 := L1_UD;
  tx_op := tx_None; tx_phase := TX_IDLE;
  tx_expcompack := false; tx_excl := false;
End;

---------------------------------------------------------------------------
-- (6) Environment-side snoop injection.  Bounded to one outstanding
-- snoop at a time so the state space stays tractable.
---------------------------------------------------------------------------

-- NOTE: these five injection rules formerly carried `& l1 != L1_I`, on
-- the reasoning that snooping an invalid line is uninteresting because
-- the RN-F just answers SnpResp_I.  That excluded l1 = I from the snoop
-- cross ENTIRELY: across 631 generated vectors the L1 state at snoop
-- injection was SC 3930 / UD 3381 / UC 3306 / SD 3235 / I zero.  The
-- constrained-random baseline did reach two x_decision cells there, so
-- the DUT behaviour on that path is evidently not trivial.  The guard
-- is dropped; Snp_any_from_I below already supplies the response, so
-- no new rules are needed.
Rule "Env_Snp_SnpClean"
  rx_snp = rx_None & SnpInjectLegal()
==>
Begin
  rx_snp := rx_SnpClean; rx_resp_owed := true; rx_rettosrc := false;
End;

-- RetToSrc injection is split PER L1 STATE.  With a single
-- state-agnostic _RTS rule, BFS fired it wherever the search happened
-- to be -- overwhelmingly on I and SC, because those are the common
-- states -- so the SR_*_D (clean-data-return) cells on UC / SD / UD
-- were never targeted at all: 10 of the x_decision holes.  One rule
-- per state makes each (op, L1 state) pair its own edge, so the
-- 2-switch target enumeration is obliged to emit a vector for each.
Rule "Env_Snp_SnpClean_RTS_from_I"
  rx_snp = rx_None & SnpInjectLegal() & l1 = L1_I & RtsEnabled()
==>
Begin
  rx_snp := rx_SnpClean; rx_resp_owed := true; rx_rettosrc := true;
End;

Rule "Env_Snp_SnpClean_RTS_from_SC"
  rx_snp = rx_None & SnpInjectLegal() & l1 = L1_SC & RtsEnabled()
==>
Begin
  rx_snp := rx_SnpClean; rx_resp_owed := true; rx_rettosrc := true;
End;

Rule "Env_Snp_SnpClean_RTS_from_UC"
  rx_snp = rx_None & SnpInjectLegal() & l1 = L1_UC & RtsEnabled()
==>
Begin
  rx_snp := rx_SnpClean; rx_resp_owed := true; rx_rettosrc := true;
End;

Rule "Env_Snp_SnpClean_RTS_from_SD"
  rx_snp = rx_None & SnpInjectLegal() & l1 = L1_SD & RtsEnabled()
==>
Begin
  rx_snp := rx_SnpClean; rx_resp_owed := true; rx_rettosrc := true;
End;

Rule "Env_Snp_SnpClean_RTS_from_UD"
  rx_snp = rx_None & SnpInjectLegal() & l1 = L1_UD & RtsEnabled()
==>
Begin
  rx_snp := rx_SnpClean; rx_resp_owed := true; rx_rettosrc := true;
End;

Rule "Env_Snp_SnpUnique"
  rx_snp = rx_None & SnpInjectLegal()
==>
Begin
  rx_snp := rx_SnpUnique; rx_resp_owed := true; rx_rettosrc := false;
End;

Rule "Env_Snp_SnpUnique_RTS_from_I"
  rx_snp = rx_None & SnpInjectLegal() & l1 = L1_I & RtsEnabled()
==>
Begin
  rx_snp := rx_SnpUnique; rx_resp_owed := true; rx_rettosrc := true;
End;

Rule "Env_Snp_SnpUnique_RTS_from_SC"
  rx_snp = rx_None & SnpInjectLegal() & l1 = L1_SC & RtsEnabled()
==>
Begin
  rx_snp := rx_SnpUnique; rx_resp_owed := true; rx_rettosrc := true;
End;

Rule "Env_Snp_SnpUnique_RTS_from_UC"
  rx_snp = rx_None & SnpInjectLegal() & l1 = L1_UC & RtsEnabled()
==>
Begin
  rx_snp := rx_SnpUnique; rx_resp_owed := true; rx_rettosrc := true;
End;

Rule "Env_Snp_SnpUnique_RTS_from_SD"
  rx_snp = rx_None & SnpInjectLegal() & l1 = L1_SD & RtsEnabled()
==>
Begin
  rx_snp := rx_SnpUnique; rx_resp_owed := true; rx_rettosrc := true;
End;

Rule "Env_Snp_SnpUnique_RTS_from_UD"
  rx_snp = rx_None & SnpInjectLegal() & l1 = L1_UD & RtsEnabled()
==>
Begin
  rx_snp := rx_SnpUnique; rx_resp_owed := true; rx_rettosrc := true;
End;

Rule "Env_Snp_SnpMakeInvalid"
  rx_snp = rx_None & SnpInjectLegal()
==>
Begin
  rx_snp := rx_SnpMakeInvalid; rx_resp_owed := true; rx_rettosrc := false;
End;

Rule "Env_Snp_SnpCleanInvalid"
  rx_snp = rx_None & SnpInjectLegal()
==>
Begin
  rx_snp := rx_SnpCleanInvalid; rx_resp_owed := true; rx_rettosrc := false;
End;

-- No RetToSrc=1 variant of SnpCleanInvalid: CHI-E.b Table 4-44 requires
-- RetToSrc = 0 for SnpCleanShared / SnpCleanInvalid / SnpMakeInvalid.

Rule "Env_Snp_SnpShared"
  rx_snp = rx_None & SnpInjectLegal()
==>
Begin
  rx_snp := rx_SnpShared; rx_resp_owed := true; rx_rettosrc := false;
End;

Rule "Env_Snp_SnpShared_RTS_from_I"
  rx_snp = rx_None & SnpInjectLegal() & l1 = L1_I & RtsEnabled()
==>
Begin
  rx_snp := rx_SnpShared; rx_resp_owed := true; rx_rettosrc := true;
End;

Rule "Env_Snp_SnpShared_RTS_from_SC"
  rx_snp = rx_None & SnpInjectLegal() & l1 = L1_SC & RtsEnabled()
==>
Begin
  rx_snp := rx_SnpShared; rx_resp_owed := true; rx_rettosrc := true;
End;

Rule "Env_Snp_SnpShared_RTS_from_UC"
  rx_snp = rx_None & SnpInjectLegal() & l1 = L1_UC & RtsEnabled()
==>
Begin
  rx_snp := rx_SnpShared; rx_resp_owed := true; rx_rettosrc := true;
End;

Rule "Env_Snp_SnpShared_RTS_from_SD"
  rx_snp = rx_None & SnpInjectLegal() & l1 = L1_SD & RtsEnabled()
==>
Begin
  rx_snp := rx_SnpShared; rx_resp_owed := true; rx_rettosrc := true;
End;

Rule "Env_Snp_SnpShared_RTS_from_UD"
  rx_snp = rx_None & SnpInjectLegal() & l1 = L1_UD & RtsEnabled()
==>
Begin
  rx_snp := rx_SnpShared; rx_resp_owed := true; rx_rettosrc := true;
End;

---------------------------------------------------------------------------
-- (7) RN-F per-(snoop opcode, L1 state) decision rules.
-- These mirror hnf_fsm_v2.m's _SNP_TABLE but from the snoopee side:
-- each rule picks a SnpResp* variant and the post-snoop L1 state.
---------------------------------------------------------------------------

-- ── SnpClean ────────────────────────────────────────────────────────
Rule "Snp_SnpClean_from_UD"
  rx_snp = rx_SnpClean & rx_resp_owed & l1 = L1_UD
==>
Begin
  l1 := L1_SC;
  rx_snp := rx_None; rx_resp_owed := false; rx_rettosrc := false; lr_valid := false;
End;

Rule "Snp_SnpClean_from_UC"
  rx_snp = rx_SnpClean & rx_resp_owed & l1 = L1_UC
==>
Begin
  l1 := L1_SC;
  rx_snp := rx_None; rx_resp_owed := false; rx_rettosrc := false; lr_valid := false;
End;

Rule "Snp_SnpClean_from_SD"
  rx_snp = rx_SnpClean & rx_resp_owed & l1 = L1_SD
==>
Begin
  l1 := L1_SC;
  rx_snp := rx_None; rx_resp_owed := false; rx_rettosrc := false; lr_valid := false;
End;

Rule "Snp_SnpClean_from_SC"
  rx_snp = rx_SnpClean & rx_resp_owed & l1 = L1_SC
==>
Begin
  rx_snp := rx_None; rx_resp_owed := false; rx_rettosrc := false; lr_valid := false;
End;

-- ── SnpUnique ───────────────────────────────────────────────────────
Rule "Snp_SnpUnique_from_UD"
  rx_snp = rx_SnpUnique & rx_resp_owed & l1 = L1_UD
==>
Begin
  l1 := L1_I;
  rx_snp := rx_None; rx_resp_owed := false; rx_rettosrc := false; lr_valid := false;
End;

Rule "Snp_SnpUnique_from_UC"
  rx_snp = rx_SnpUnique & rx_resp_owed & l1 = L1_UC
==>
Begin
  l1 := L1_I;
  rx_snp := rx_None; rx_resp_owed := false; rx_rettosrc := false; lr_valid := false;
End;

Rule "Snp_SnpUnique_from_SD"
  rx_snp = rx_SnpUnique & rx_resp_owed & l1 = L1_SD
==>
Begin
  l1 := L1_I;
  rx_snp := rx_None; rx_resp_owed := false; rx_rettosrc := false; lr_valid := false;
End;

Rule "Snp_SnpUnique_from_SC"
  rx_snp = rx_SnpUnique & rx_resp_owed & l1 = L1_SC
==>
Begin
  l1 := L1_I;
  rx_snp := rx_None; rx_resp_owed := false; rx_rettosrc := false; lr_valid := false;
End;

-- ── SnpMakeInvalid (no data ever returned per CHI-E) ───────────────
Rule "Snp_SnpMakeInvalid_any"
  rx_snp = rx_SnpMakeInvalid & rx_resp_owed
==>
Begin
  l1 := L1_I;
  rx_snp := rx_None; rx_resp_owed := false; rx_rettosrc := false; lr_valid := false;
End;

-- ── SnpCleanInvalid ────────────────────────────────────────────────
Rule "Snp_SnpCleanInvalid_from_dirty"
  rx_snp = rx_SnpCleanInvalid & rx_resp_owed & IsDirty(l1)
==>
Begin
  l1 := L1_I;
  rx_snp := rx_None; rx_resp_owed := false; rx_rettosrc := false; lr_valid := false;
End;

Rule "Snp_SnpCleanInvalid_from_clean"
  rx_snp = rx_SnpCleanInvalid & rx_resp_owed &
  (l1 = L1_UC | l1 = L1_SC)
==>
Begin
  l1 := L1_I;
  rx_snp := rx_None; rx_resp_owed := false; rx_rettosrc := false; lr_valid := false;
End;

-- ── SnpShared (hint: peer flushes dirty, keeps shared copy) ─────────
-- A dirty line passes the dirty data to Home (SnpRespData_SC_PD) and
-- stays Shared.  CHI-E.b allows only SC / SD / I after SnpShared, so
-- UD -> UC (as previously modelled) is illegal; the snpshared unit
-- test confirms the RTL ends in SC.
Rule "Snp_SnpShared_from_dirty"
  rx_snp = rx_SnpShared & rx_resp_owed & IsDirty(l1)
==>
Begin
  l1 := L1_SC;
  rx_snp := rx_None; rx_resp_owed := false; rx_rettosrc := false; lr_valid := false;
End;

Rule "Snp_SnpShared_from_clean"
  rx_snp = rx_SnpShared & rx_resp_owed &
  (l1 = L1_UC | l1 = L1_SC)
==>
Begin
  If l1 = L1_UC Then l1 := L1_SC; End;
  rx_snp := rx_None; rx_resp_owed := false; rx_rettosrc := false; lr_valid := false;
End;

-- ── Snoop arrives but line is already I ────────────────────────────
-- Race: the env injected a snoop while we held a copy; before we
-- responded, the RN-F's own CompAck (or another invalidating action)
-- dropped L1 to I.  Per CHI E.b, the RN-F responds SnpResp_I.
Ruleset s : RxSnp Do
  Rule "Snp_any_from_I"
    rx_snp = s & s != rx_None & rx_resp_owed & l1 = L1_I
  ==>
  Begin
    rx_snp := rx_None; rx_resp_owed := false; rx_rettosrc := false; lr_valid := false;
  End;
EndRuleset;

---------------------------------------------------------------------------
-- Safety invariants
---------------------------------------------------------------------------

-- L1 state is always a CHI-legal value (vacuous given enum, but kept
-- as a placeholder for future multi-line / multi-RNF extensions).
Invariant "L1StateValid"
  l1 = L1_I | l1 = L1_SC | l1 = L1_UC | l1 = L1_SD | l1 = L1_UD;

-- TX_IDLE iff no outstanding REQ.
Invariant "TxIdleMeansNoOp"
  (tx_phase = TX_IDLE) -> (tx_op = tx_None);

Invariant "TxBusyMeansHasOp"
  (tx_phase != TX_IDLE) -> (tx_op != tx_None);

-- The CompData_UC marker lives only until the ReadClean's CompAck.
Invariant "RespUCOnlyAwaitingReadCleanAck"
  tx_uc -> (tx_phase = TX_AWAIT_COMPACK_CLEAN & tx_op = tx_ReadClean);

-- ExpCompAck only set during an outstanding TX with an ack-bearing op.
Invariant "ExpCompAckOnlyDuringTx"
  tx_expcompack -> (tx_phase != TX_IDLE);

-- Cannot send CompAck on an op that doesn't expect one.
Invariant "CompAckOnlyForAckBearing"
  ((tx_phase = TX_AWAIT_COMPACK_CLEAN | tx_phase = TX_AWAIT_COMPACK_DIRTY) &
   tx_expcompack) ->
    (tx_op = tx_ReadClean | tx_op = tx_ReadUnique | tx_op = tx_CleanUnique);

-- A CleanUnique is issued only from a Shared line, and while it is
-- pending a snoop can only keep that line or invalidate it (no snoop
-- promotes a line), so it is never seen with a Unique line.
Invariant "CleanUniqueOnlyFromSharedOrLost"
  (tx_op = tx_CleanUnique) -> (IsShared(l1) | l1 = L1_I);

-- Only the LR miss (ReadClean) and the SC upgrade (CleanUnique) are
-- exclusive, and the bit does not outlive the request.
Invariant "ExclOnlyOnLrScRequests"
  tx_excl -> (tx_op = tx_ReadClean | tx_op = tx_CleanUnique);

-- DIRTY-phase reachable only via CompData_UD_PD to a ReadUnique
-- (ReadClean may only end UC / SC, CHI-E.b Table 4-5).
Invariant "DirtyPhaseOnlyForReads"
  (tx_phase = TX_AWAIT_COMPACK_DIRTY) -> (tx_op = tx_ReadUnique);

-- rx_resp_owed iff there's a pending snoop.
Invariant "SnoopOwnedIffPending"
  rx_resp_owed = (rx_snp != rx_None);

-- CHI-E.b 4.11.2: no snoop is pending between a completion and its
-- CompAck / CopyBack WriteData.  Holds because snoops are injected only
-- where SnpInjectLegal() and completions wait for a pending snoop.

Invariant "NoSnoopAfterCompletion"
  (rx_snp != rx_None) -> SnpInjectLegal();
