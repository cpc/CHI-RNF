#!/usr/bin/env python3
# Copyright (c) 2026 Customized Parallel Computing (CPC) Group, Tampere University
#
# SPDX-License-Identifier: Apache-2.0
"""Judge litmus cosim runs against the RVWMO model (herd), not the harness.

The litmus harness (gem5_co_simulation/sw/litmus/harness.h) writes FAIL as
soon as the test's `exists` outcome is observed, whether RVWMO allows that
outcome or not.  A violation is only an outcome herd says is never
observable.  This joins each run_cosim.sh verdict with the model result:

  herd Never     + harness FAIL  -> VIOLATION
  herd Never     + harness PASS  -> ok (forbidden outcome not seen)
  herd Sometimes + harness FAIL  -> ok (allowed outcome seen)
  herd Sometimes + harness PASS  -> ok (allowed outcome not seen)

usage: litmus_check.py <gem5_co_simulation/sw> <run_cosim.sh output file>
   run output = the verdict lines of `run_cosim.sh <label> litmus_<name>` runs
exit status 1 if any violation or any test without a verdict.
"""
import os, re, sys, glob
from collections import Counter

if len(sys.argv) != 3:
    sys.exit(__doc__)
sw, runs = sys.argv[1:3]
herd = {}
for ln in open(os.path.join(sw, 'litmus-tests-riscv/model-results/herd.logs')):
    m = re.match(r'Observation (\S+) (Never|Sometimes|Always)', ln)
    if m:
        herd[m.group(1)] = m.group(2)
model = {}   # ported C name -> (litmus name, herd observation)
for f in sorted(glob.glob(os.path.join(sw, 'litmus/ported/*.c'))):
    src = re.search(r'from (\S+\.litmus)', open(f).readline())
    name = open(src.group(1)).readline().split()[1] if src and os.path.exists(src.group(1)) else '?'
    model[os.path.basename(f)[:-2]] = (name, herd.get(name, '?'))
verdict = {}
for ln in open(runs):
    m = re.match(r'\S+\s+litmus_(\S+)\s+(PASS|FAIL\(line \d+\)|TIMEOUT|HANG|TOHOST=\S+)\s', ln)
    if m:
        verdict[m.group(1)] = m.group(2)
cnt, bad = Counter(), []
for t, (name, obs) in model.items():
    v = verdict.get(t, 'not run')
    seen = v.startswith('FAIL')
    if v != 'PASS' and not seen:
        res = 'NO VERDICT'
    elif obs == 'Never':
        res = 'VIOLATION' if seen else 'ok: forbidden, not seen'
    elif obs == 'Sometimes':
        res = 'ok: allowed, seen' if seen else 'ok: allowed, not seen'
    else:
        res = f'unknown model result ({obs})'
    cnt[res] += 1
    if not res.startswith('ok'):
        bad.append((name, v, res))
    print(f'{name:28} herd={obs:10} {v:16} {res}')
print()
for k, n in sorted(cnt.items()):
    print(f'{n:4}  {k}')
sys.exit(1 if bad else 0)
