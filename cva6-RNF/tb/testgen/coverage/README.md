# Reproducing the coverage results

How the coverage numbers of this RTL are produced. The expected numbers are
from the latest full run, 2026-12-10, on the current RTL. Each section is
one result and the commands that give it.

## Tools and environment

| Tool | Version used |
|---|---|
| Questa | 2024.2_2 (64-bit) |
| gem5 | 25.0, built `X86_CHI` (in the gem5_co_simulation checkout) |
| RISC-V toolchain | riscv64-unknown-elf gcc 10.2 (2020.12.8) |
| rumur | on `PATH` (Murphi model checking for vector generation) |
| SystemC-Components (SCC) | installed, for the cosim SystemC bridge |

```sh
export QUESTA=/path/to/questasim          # directory holding bin/vsim
export MTI_VCO_MODE=64                    # the scripts set it too; without it bin/vsim may start 32-bit
export LM_LICENSE_FILE=...                # your Questa licence
export GEM5_COSIM=/path/to/gem5_co_simulation   # system level only
export LIBSOC=/path/to/scc_install              # system level only (bridge build)
```

`run_all_coverage.sh` runs sections 1, 3 and 4 in one go, with the
settings of the 2026-12-10 run: the IP level with the compressed set, the
cosim software and tops, the system level on 1, 2 and 4 cores, and the
union with the exclusions. Section 3 says which gem5_co_simulation branch
to use.

```sh
cd cva6-RNF/tb/testgen/coverage
RV_PREFIX=riscv64-unknown-elf- OUT=$PWD/out_all ./run_all_coverage.sh   # compressed vector set
VECSET=full ./run_all_coverage.sh               # full vector set at the IP level
STAGES="cosim union" ./run_all_coverage.sh      # only some stages: ip sw tops cosim union
```

Results go under `OUT`; the final table is `OUT/excl_report_union.txt`.
The sections below give the same steps one by one.

## 1. IP level: functional and code coverage

Murphi-vector sweep (`+USE_TRIGGERS`) plus the directed unit tests at CHI
data widths 128/256/512, merged, with the FSM exclusion for the 16 B L1D
build (`../coverage_exclude_rnf_fsm_l1d128.do`). `VECSET` picks the vector
set: `full` (the default; `../vectors_rnf`, 8,375 vectors from
`gen_from_rnf.py`) or `compressed` (`../vectors_rnf_prefix_shared`, 218
hub vectors from `gen_from_rnf_prefix_shared.py`), which reaches the same
222 bins and is what the latest runs use. Vector directories are not in
git: a missing set is generated (needs rumur), an existing one is used
as it is, so delete it after changes to the Murphi model.

```sh
cd cva6-RNF/tb/testgen/coverage
./run_ip_coverage.sh                     # full set, ~25 min at 20 parallel jobs
VECSET=compressed ./run_ip_coverage.sh   # compressed set, a few minutes
```

`VECSET` also sets `PATTERN` and `PER_VEC_TIMEOUT` for `run_all_rnf.sh`
(full: `*.txt`, 30 s; compressed: `hub_*.txt`, 900 s); set either, or
`VEC_DIR`, to override.

Expected with the compressed set (2026-12-10): 218/218 vectors pass;
unit tests 80 pass, 31 skip, 0 fail; 222/222 functional bins (6
covergroups, see `../COVERAGE_MODEL.md`), from the sweep alone; RN-F code
coverage (instance `/rnf_ip_tb/u_dut`, recursive) statements 94.28%,
branches 87.12%, conditions 72.39%, expressions 81.80%, FSM states 34/34,
FSM transitions 54/69.

## 2. Directed vs constrained random

```sh
cd cva6-RNF/tb/testgen
SEEDS=10 COUNT=1500 ./run_random_seeds.sh   # ~1 h; summary in convergence_out/convergence_summary.txt
```

The directed side is the compressed set (`gen_from_rnf_prefix_shared.py`,
218 vectors, 22,860 planned DRIVE events); the random alphabet is matched to
it (`gen_random_vectors.py --match-dir`, 32 event types). Expected: directed
222/222 bins at 13,935 executed events; random best seed 204/222 (91.9%),
none reaches 92%; race bins 42/42 directed, 20 to 26 of 42 per random seed.

## 3. System level: gem5 + Questa co-simulation

Use gem5_co_simulation branch `chi_tlm` with its `gem5` submodule
(`git submodule update --init gem5`), and build gem5 `X86_CHI` from it.
`sw/include/{crt.S,encoding.h,syscalls.c,util.h}` there are relative
symlinks to a chi-rnf checkout's `cva6-RNF/sw/include/`; if they do not
resolve in your layout, repoint them to this repository's
`cva6-RNF/sw/include/`.

Build the tops (SystemC bridge with `CHI_DW=512`, vlog, vopt for 1/2/4 cores,
with the coverage tops) and the software:

```sh
cva6-RNF/tb/cosim/scripts/build_cosim_tops.sh
cd $GEM5_COSIM/sw
for h in 1 2 4; do make -B RV_PREFIX=<riscv64-unknown-elf-> HARTS=$h DS_N=16 ds app
                   mkdir -p ../bins/h$h && cp build/ds_*.bin build/app_*.bin ../bins/h$h/; done
make -B RV_PREFIX=<riscv64-unknown-elf-> HARTS=2 all          # directed test_*
cp $(ls build/test_*.bin | grep -v 'test_1[78]') ../bins/h1/  # single-hart: run on 1 core
```

test_17/18 (NC loads/stores) hang on this RTL (no ReadNoSnp) and are left
out.

The tops above use CHI DAT width 512 on the RTL side, the width all the
results below were measured at. For 256 or 128, build a separate library
(`cva6-RNF/work_dw<DW>`) and point `run_cosim.sh` at it:

```sh
DW=256 CORES=2 COVERAGE=0 cva6-RNF/tb/cosim/scripts/build_cosim_tops.sh
WORKLIB=$PWD/cva6-RNF/work_dw256 cva6-RNF/tb/cosim/scripts/run_cosim.sh dw256 test_02_atomic
```

The bridge's `CHI_DW` must equal the RTL width (the script builds it so):
it sets the link credits per line and the spacing of the line flits sent to
the RN-F, and a mismatch hangs at boot. The link to gem5 always carries a
whole 64-byte line; the adapter in `riscv_rnf_gem5_tb.sv` passes only the
beats a sub-line transfer covers (NonCopyBackWrData, CompData for atomics and
ReadNoSnp < 64 B), as CHI requires. On 2 December 2026 the atomic tests
(test_01/02/06/11/19/20) and ds_stack passed at 512, 256 and 128.

Correctness (one run, verdict from the CVA6 commit trace):

```sh
BINDIR=$GEM5_COSIM/bins/h2 cva6-RNF/tb/cosim/scripts/run_cosim.sh check ds_stack
# other core counts: NRNF=<n> OPT=tb_chi_system_gem5_c<n> BINDIR=$GEM5_COSIM/bins/h<n>
python3 cva6-RNF/tb/cosim/scripts/memcheck.py cosim-runs/check/ds_stack   # stale-load replay
```

Expected: all 14 ds_* and 3 app_* pass on 1, 2 and 4 cores. On 4 cores
`memcheck.py` flags lock-word LRs read 3 to 3.5 µs after another hart's
release; they clear with `--slack-ns 20000` (commit order vs memory order).

System-level code coverage, per core count:

```sh
S=cva6-RNF/tb/cosim/scripts
export OUTROOT=$PWD/cosim-runs SIM_NS=20000000 WALL=1500   # 20 ms simulated, 1500 s wall per program
for n in 1 2 4; do $S/run_cosim_coverage.sh $n $GEM5_COSIM/bins/h$n; done
```

Set `SIM_NS`: the script's default, 8 ms, ends some programs early
(test_07 runs to about 18 ms). Make one call per core count: each call
writes the label `cov-c<N>` and empties its `verdicts.txt`, so a second
call with the same core count overwrites the first one's verdicts. This is
why the test_* programs are in `bins/h1`.

Expected (2026-12-10): 34/35 on 1 core (17 ds/app + 18 test_*), 17/17 on 2
and 17/17 on 4. The failure is test_07_lrsc_stress at line 81, a test
assumption: it expects an AMO between LR and SC to leave the reservation,
and this RN-F clears it. Its `[CHI_MON] DEADLOCK` messages on atomics are
known monitor noise.

## 4. IP + system level with the re-derived exclusions

Questa does not merge RN-F instances across the IP and cosim compiles, so the
union is taken item by item (`cov_union.py`), with the IP items as the
denominator. `excl_spec.tsv` holds the exclusions re-derived by two
rules (only uncovered items; only arms tied with certainty to dead code,
class A, or an agent neither testbench has, class B); each range cites its
reason. Its line numbers are for the current RTL (last carried over on
2026-12-10, matched line for line by text): re-derive after RTL edits.

```sh
cd cva6-RNF/tb/testgen/coverage
python3 excl_report.py excl_spec.tsv out_ip/ip_details.txt \
    <OUTROOT>/cov-c1/details.txt <OUTROOT>/cov-c2/details.txt <OUTROOT>/cov-c4/details.txt
```

Expected (2026-12-10, compressed set + unit tests + cosim 1/2/4 cores):

| | Statements | Branches | Conditions | Expressions |
|---|---|---|---|---|
| IP alone, excl A+B | 98.42% | 92.95% | 76.67% | 82.79% |
| IP + cosim, no excl | 94.91% | 88.27% | 74.09% | 83.00% |
| IP + cosim, excl A+B | 99.07% | 94.17% | 78.46% | 84.01% |

Per block, rx_control and rnf_link conditions are lowest (63.6%, 69.2%).
Toggles are counted per instance here, not comparable to Questa's
recursive summary.

## 5. RVWMO litmus tests

```sh
cd $GEM5_COSIM/sw
python3 -I litmus/port.py --batch litmus-tests-riscv/tests/non-mixed-size/BASIC_2_THREAD
make -B RV_PREFIX=<riscv64-unknown-elf-> HARTS=2 litmus \
  LITMUS_CFLAGS="-march=rv64imafdc -mabi=lp64d -mcmodel=medany -O1 -g -static -nostdlib -nostartfiles -I$PWD/include -DPITON_NUMTILES=2 -Ilitmus"
for t in $(ls build | sed -n 's/^\(litmus_.*\)\.bin$/\1/p'); do
  BINDIR=$PWD/build <repo>/cva6-RNF/tb/cosim/scripts/run_cosim.sh litmus $t 6000000 900
done > litmus.txt
python3 <repo>/cva6-RNF/tb/cosim/scripts/litmus_check.py $PWD litmus.txt
```

The `LITMUS_CFLAGS` override drops `_zifencei`, which gcc 10.2 does not know.
`litmus_check.py` judges each run against herd's model results, not the
harness verdict (the harness fails on any observed outcome, allowed or not).
Expected: 36 tests, 0 violations; 14 forbidden outcomes not seen; of the 22
allowed ones, SB and SB+fence.rw.rw+po seen (which allowed outcomes show up
varies with timing).
