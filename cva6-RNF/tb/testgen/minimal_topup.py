#!/usr/bin/env python3
# Copyright (c) 2026 Customized Parallel Computing (CPC) Group, Tampere University
#
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at:
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
# implied.  See the License for the specific language governing
# permissions and limitations under the License.
"""
Smallest top-up for a compressed sweep, from per-vector coverage.

Reads the functional bins the base run (e.g. the merged prefix-shared
UCDB) leaves at zero, reads the bins each candidate vector's own UCDB
covers (e.g. run_topup_logs/*.ucdb), and picks a small set of candidate
vectors covering every missed bin (greedy set cover; ties go to the
vector with fewer DRIVE events).  The picked vectors are copied to
--outdir so run_all_rnf.sh can replay just them.

Bins are keyed by covergroup instance, coverpoint / cross and bin name.  The
report collapses zero cross bins into wildcard rows such as
<*,SnpUnique,WriteBackFull>; a missed wildcard row counts as covered by
any concrete bin it matches.  ignore_bin / illegal_bin / default rows
are skipped.

Usage:
  python3 minimal_topup.py --base run_prefix_shared_cov_merged.ucdb \\
      --cand-ucdbs run_topup_logs --cand-vecs vectors_rnf_topup \\
      --outdir vectors_rnf_topup_min [--jobs 32]
"""

import argparse
import concurrent.futures as cf
import fnmatch
import glob
import os
import re
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
TYPE_RE = re.compile(r"^\s*TYPE\s+(\S+)")
CP_RE = re.compile(r"^\s*(Coverpoint|Cross)\s+(\S+)")
BIN_RE = re.compile(r"^\s*((?:default |ignore_|illegal_)?bin)\s+(.+?)\s+(\d+)\s+\d+\s+\S+\s+(\S+)")
BIN_HEAD_RE = re.compile(r"^\s*((?:default |ignore_|illegal_)?bin)\s+(\S+)\s*$")
NUMS_RE = re.compile(r"^\s+(\d+)\s+\d+\s+\S+\s+(\S+)")


def vcover_bins(ucdb):
    """Return (covered, zero): sets of (type, point, bin) keys."""
    out = subprocess.run(["vcover", "report", "-details", "-cvg", ucdb],
                         capture_output=True, text=True).stdout
    covered, zero = set(), set()
    cg = pt = None
    pending = None
    for line in out.splitlines():
        # Bins are listed under each "Covergroup instance" section (the
        # TYPE sections only carry totals in a merged report).
        if line.lstrip().startswith("Covergroup instance"):
            cg = line.split()[-1].replace("\\", "").rsplit("/", 1)[-1]
            pt = None
            continue
        if TYPE_RE.match(line):
            cg = None
            continue
        if cg is None:
            continue
        m = CP_RE.match(line)
        if m:
            pt = m.group(2)
            continue
        if pt is None:
            continue
        kind = name = cnt = None
        m = BIN_RE.match(line)
        if m:
            kind, name, cnt = m.group(1), m.group(2).strip(), int(m.group(3))
        else:
            m = BIN_HEAD_RE.match(line)
            if m:                           # long bin name: numbers on the next line
                pending = (m.group(1), m.group(2))
                continue
            m = NUMS_RE.match(line)
            if m and pending:
                kind, name, cnt = pending[0], pending[1], int(m.group(1))
            pending = None
        if kind is None:
            continue
        pending = None
        if kind != "bin":
            continue
        key = (cg, pt, name)
        (covered if cnt > 0 else zero).add(key)
    return covered, zero


def matches(pattern_key, key):
    if pattern_key[:2] != key[:2]:
        return False
    pat = pattern_key[2]
    if "*" not in pat:
        return pat == key[2]
    return fnmatch.fnmatchcase(key[2], pat.replace("[", "[[]"))


def n_drive(vec):
    try:
        with open(vec) as f:
            return sum(1 for l in f if "| DRIVE" in l)
    except OSError:
        return 10 ** 6


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True, help="merged UCDB of the base run")
    ap.add_argument("--cand-ucdbs", required=True, help="dir of per-vector candidate UCDBs")
    ap.add_argument("--cand-vecs", required=True, help="dir of the candidate vector .txt files")
    ap.add_argument("--outdir", required=True)
    ap.add_argument("--jobs", type=int, default=32)
    args = ap.parse_args()

    base_cov, base_zero = vcover_bins(args.base)
    missed = sorted(base_zero)
    print(f"base: {len(base_cov)} covered bin rows, {len(missed)} missed:")
    for k in missed:
        print(f"  {k[0]} / {k[1]} / {k[2]}")
    if not missed:
        return 0

    ucdbs = sorted(glob.glob(os.path.join(args.cand_ucdbs, "*.ucdb")))
    # A missed wildcard row (<*,*,WriteBackFull>) stands for several
    # concrete bins; each must be covered, so expand it into the concrete
    # bins the candidates cover.  Whatever no candidate covers stays as
    # the wildcard and is reported as not covered.
    hits = {}
    with cf.ThreadPoolExecutor(max_workers=args.jobs) as ex:
        for u, (cov, _) in zip(ucdbs, ex.map(vcover_bins, ucdbs)):
            h = {k for k in cov if any(matches(m, k) for m in missed)}
            if h:
                hits[os.path.splitext(os.path.basename(u))[0]] = h
    print(f"candidates scanned: {len(ucdbs)}, hitting a missed bin: {len(hits)}")
    concrete = set().union(*hits.values()) if hits else set()
    unseen = {m for m in missed if not any(matches(m, k) for k in concrete)}
    print(f"missed bins after expanding wildcards: {len(concrete)} "
          f"(+{len(unseen)} rows no candidate touches)")
    missed = sorted(concrete | unseen)

    need = set(concrete)
    chosen = []
    while need:
        best = max(hits, key=lambda v: (len(hits[v] & need),
                                        -n_drive(os.path.join(args.cand_vecs, v + ".txt"))),
                   default=None)
        if best is None or not (hits[best] & need):
            break
        chosen.append(best)
        need -= hits[best]

    os.makedirs(args.outdir, exist_ok=True)
    for old in glob.glob(os.path.join(args.outdir, "*.txt")):
        os.remove(old)
    total = 0
    for v in chosen:
        src = os.path.join(args.cand_vecs, v + ".txt")
        shutil.copy(src, args.outdir)
        d = n_drive(src)
        total += d
        print(f"  pick {v}  ({d} DRIVE): " +
              "; ".join(f"{k[1]} {k[2]}" for k in sorted(hits[v] & set(missed))))
    print(f"minimal top-up: {len(chosen)} vectors, {total} DRIVE events -> {args.outdir}")
    need |= unseen
    if need:
        print("NOT covered by any candidate:")
        for k in sorted(need):
            print(f"  {k[0]} / {k[1]} / {k[2]}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
