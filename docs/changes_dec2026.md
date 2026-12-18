# Changes September - December 2026

The RN-F RTL received coherence and protocol fixes, most of them found in gem5 co-simulation and the new directed tests, together with link-layer improvements and removal of dead logic. The IP-level testbench gained directed unit tests and a more complete, CHI-ordered HN-F model; it runs at every CHI data width and with Verilator. The Murϕ model now follows the CHI-E.b snoop ordering.

Coverage improved in both precision and reach. The functional bins now hold only combinations that CHI and this RTL allow, and a compressed set of directed vectors covers every one of them. The unit tests reach RTL paths the vectors cannot drive, such as instruction fill, full buffers, write-back bursts, link deactivation and credit stalls. Removing dead logic and re-deriving the exclusions, each with a stated reason, leaves only reachable code in the measurement. Together these raise RN-F code coverage on all four metrics above the NorCAS'26 version. The coverages are reproducible with `./run_all_coverage.sh` in `cva6-RNF/tb/testgen/coverage`. More about reproducing the numbers in [tb/coverage/README.md](../cva6-RNF/tb/testgen/coverage/README.md).

## RN-F RTL (`cva6-RNF/cache`)

- **Coherence fixes from gem5 co-simulation:**
  - store-buffer address match at 64 B, not 16 B;
  - response encoder acks only on latch, so a back-to-back NoC3 message is no longer lost;
  - WMT alias bits for 64 B L1.5 lines against 16 B L1D lines;
  - SC in two passes, so the L1D is not refilled with pre-SC data.
- **LR/SC:** a last-LR reservation register, so an SC pairs only with the most recent LR.
- **Snoops and write-backs:**
  - back-to-back snoops on a line in WriteBack return the data only once;
  - a dataless snoop colliding with a pending write-back gets a dataless SnpResp.
- **Requests and responses:**
  - WriteNoSnpPtl completes on CompDBIDResp;
  - the number of data beats follows the request size;
  - a ReadReceipt arriving after CompData is accepted;
  - unique TxnIDs for WriteBackFull;
  - `request_register` signals full;
  - Device MemAttr for the boot and IO regions (`RNF_NO_ORDERED_IO` keeps the old behaviour for gem5).
- **Link layer:**
  - `tx_link_enable` input;
  - new `rnf_tx_activity` drives TXSACTIVE and keeps the link up while busy;
  - L-credits are returned with LCrdReturn on deactivation;
  - incoming LCrdReturn flits are not passed on as protocol flits;
- **Cleanup:**
  - single-entry TXDAT buffer;
  - unused RetryAck/PCrdGrant send path removed;
  - dead arms removed from `response_encoder`, `txreq_encoder` and `rnf_pipeline`;
  - `rx_control` tidied;

## IP-level testbench (`cva6-RNF/tb`)

- **Directed unit tests:** 37 tests, `+UNIT_TEST=<name>`. They cover:
  - reads, CleanUnique, write-backs, ReadNoSnp and WriteNoSnp;
  - every AMO from every L1 state (`atomic_states`);
  - all snoop types, forwarding snoops, separate responses and beat order;
  - CleanUnique races, RX buffer fill, WriteBack bursts;
  - instruction fill, link deactivation and reactivation, TX credit hold;
  - LR/SC (24 cases) and pipeline stalls.
- **HN-F responder:**
  - REQ queue with one directive per REQ;
  - CHI-legal snoop and completion ordering;
  - separate responses, beat order and forwarding snoops;
  - an atomic's old value from Home's copy;
  - CHI link model and TX credit limits.
- **CHI data width:** 128, 256 or 512 bits, chosen per run (`RNF_IP_DW`, `-D`).
- **Feature switches and checking:**
  - RTL feature switches (`rnf_ip_features.svh`);
  - stricter checkers, and the `SNP_MON` / `MEM_ORACLE` fixes.
- **Bounded-loop waits:** the CPU-port tasks wait with bounded loops instead of `fork`/`join_any` + `disable`, and three tests that depended on the old timing are fixed.
- **Verilator:** `make rnf-ip-verilator`, `-sim` and `-unit` build and run the IP testbench with Verilator 5.054 or later (no coverage).

## Test generation (`tb/testgen`)

- **Murϕ model:**
  - CHI-legal snoop ordering, CleanUnique and LR/SC;
  - CompData_UC for ReadClean;
  - no non-cacheable loads without ReadNoSnp;
- **Vector sets:**
  - compressed prefix-shared set (218 vectors, same 222 bins as the full 8,375);
  - alphabet-matched random baseline for the directed-versus-random comparison.
- **Scripts:** tools are found portably, and FAIL detection is stricter.

## Coverage (`tb/rnf_coverage`, `tb/testgen/coverage`)

- **Coverage model:** covergroups with 222 bins (per-line L1 transitions, SC upgrade, CleanUnique, legal snoop races).
- **Why the bin count changed:**
  - The Murϕ model now enforces the CHI-E.b 4.11.2 snoop ordering and completes CopyBack with CompDBIDResp, so bins for snoops between a completion and its CompAck, and for a CopyBack with a separate Comp, are removed.
  - Race bins count only snoops to the outstanding request's own line, without the orderings 4.11.2 forbids.
  - Request-issuance and L1-transition bins follow this RTL (no CleanUnique) and the L1 state tracked per line.
  - Code coverage is measured on the cleaned-up RTL, with exclusions re-derived for it.
- **Coverage-run fixes:**
  - corrected L1-state probe paths;
  - the phase tracker no longer stays stuck after a write;
  - current design-unit names in the convergence script;
  - the gem5 testbench no longer hangs with coverage on;
  - code-coverage exclusions re-derived for the current RTL.
- **RN-F Coverage:**
  - scripts to reproduce it: `run_ip_coverage.sh`, `run_cosim_coverage.sh`, `cov_union.py`, `excl_report.py`;
  - exclusions in `excl_spec.tsv`, class A (dead by construction) and class B (no agent drives it), each with its reason.
- **Running it:**
  - `VECSET=full|compressed` selects the vector set;
  - `run_all_coverage.sh` runs the whole comparison in one command.

## gem5 co-simulation (`tb/cosim`)

- **Data width:** sub-line DAT transfers at CHI data widths 256 and 128.
- **Scripts:** build the tops for 1, 2 and 4 cores (with coverage), run and check programs, replay memory against the commit trace (`memcheck.py`), and collect coverage per core count.

## Documentation

- **`Readme.md`:**
  - Prerequisites section: tools per flow, versions and environment, without the FPGA flow;
  - Verilator commands;
  - `COVERAGE=1` shown as optional.
- **IP testing:**
  - `RNF_IP_TESTING.md` updated, now with a Verilator section;
  - new `RNF_IP_UNIT_TESTS.md`.
- **Coverage:**
  - `COVERAGE_MODEL.md` rewritten;
  - `coverage/README.md` gives the reproduction steps, which match the 2026-12-10 run.

## Results

| Run | Result |
|---|---|
| Unit tests, DW 128/256/512 | 80 pass, 0 fail, 31 skip (Questa and Verilator) |
| Compressed vector set | 218/218 (Questa at DW 256; Verilator at 128, 256 and 512) |
| Functional coverage | 222/222 bins |
| gem5 co-simulation, 1/2/4 cores | 34/35, 17/17, 17/17 (`test_07` fails on its own test assumption) |
| RN-F code coverage, IP + cosim, exclusions A+B | statements 99.07%, branches 94.17%, conditions 78.46%, expressions 84.01% |
