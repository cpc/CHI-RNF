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
Top-up vectors for a prefix-shared (compressed) sweep.

A prefix-shared vector walks I -> hub once and then chains every target
tail of that hub.  Only the first tail is guaranteed to start in the hub
state; later tails start wherever the previous one left the RN-F.  The
replay reports each DRIVE event whose @trig precondition never held as
"[TRIG_MISS_IDX] <drive index>" (rnf_ip_tb.sv, await_trigger).

This script maps those indices back to tails and emits, for every tail
with a miss, a standalone vector: the hub's prefix followed by that
tail's two edges -- the same shape gen_from_rnf_prefix_shared.py emits
for small hubs.  A miss inside the prefix means the hub itself was not
reached, so every tail of that hub is topped up.

Limits: only SW and snoop events are trigger-checked (Env_* responses
are popped on TXREQ), and a trigger checks tx_phase / tx_op only, not
the L1 state, so a tail can drift without a miss.

Usage:
  python3 topup_prefix_shared.py [--vecdir vectors_rnf_prefix_shared]
                                 [--logdir run_prefix_shared_logs]
                                 [--outdir vectors_rnf_topup]
"""

import argparse
import glob
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
STEP_RE = re.compile(r"^\s*(\d+)\s*\|\s*(DRIVE|OBSRV)\s*\|")
TAIL_RE = re.compile(r"^# --- tail (\d+) ---")
MISS_RE = re.compile(r"\[TRIG_MISS_IDX\]\s+(\d+)")


def parse_hub(path):
    """Return (header_lines, prefix_steps, tails, drive_owner).

    drive_owner[i] is the tail index of DRIVE event i, or None for the
    prefix."""
    header, prefix, tails = [], [], []
    drive_owner = []
    cur = None
    with open(path) as f:
        for line in f:
            line = line.rstrip("\n")
            m = TAIL_RE.match(line)
            if m:
                cur = int(m.group(1))
                tails.append([])
                continue
            m = STEP_RE.match(line)
            if not m:
                if cur is None and line.startswith("#"):
                    header.append(line)
                continue
            (prefix if cur is None else tails[cur]).append(line)
            if m.group(2) == "DRIVE":
                drive_owner.append(cur)
    return header, prefix, tails, drive_owner


def renumber(steps):
    out = []
    for i, line in enumerate(steps):
        out.append(STEP_RE.sub(lambda m: f"{i:3d} | {m.group(2):6s} |", line, count=1))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--vecdir", default=os.path.join(HERE, "vectors_rnf_prefix_shared"))
    ap.add_argument("--logdir", default=os.path.join(HERE, "run_prefix_shared_logs"))
    ap.add_argument("--outdir", default=os.path.join(HERE, "vectors_rnf_topup"))
    args = ap.parse_args()

    os.makedirs(args.outdir, exist_ok=True)
    for old in glob.glob(os.path.join(args.outdir, "topup_*.txt")):
        os.remove(old)

    n_hubs = n_tails = n_top = n_prefix_miss = n_nolog = 0
    for vec in sorted(glob.glob(os.path.join(args.vecdir, "hub_*.txt"))):
        base = os.path.splitext(os.path.basename(vec))[0]
        log = os.path.join(args.logdir, base + ".log")
        header, prefix, tails, owner = parse_hub(vec)
        n_hubs += 1
        n_tails += len(tails)
        if not os.path.exists(log):
            n_nolog += 1
            missed = set(range(len(tails)))
        else:
            with open(log, errors="replace") as f:
                idx = [int(m.group(1)) for m in MISS_RE.finditer(f.read())]
            missed = set()
            for i in idx:
                if i < 0 or i >= len(owner):
                    continue
                if owner[i] is None:
                    missed = set(range(len(tails)))
                    n_prefix_miss += 1
                    break
                missed.add(owner[i])
        hub_line = next((h for h in header if h.startswith("# Target:")), "# Target: ?")
        for t in sorted(missed):
            steps = renumber(prefix + tails[t])
            name = f"topup_{base[4:]}_t{t:03d}.txt"
            with open(os.path.join(args.outdir, name), "w") as f:
                f.write(f"{hub_line}  tail={t}\n")
                f.write(f"# Top-up: tail {t} of {base}.txt missed a trigger in the chained run;\n")
                f.write("#         replayed standalone from the hub prefix.\n")
                f.write("# Format: step | kind | event | rule | from -> to  @trig{...} @assert{...}\n")
                f.write("#" + "-" * 78 + "\n")
                f.write("\n".join(steps) + "\n")
            n_top += 1

    print(f"hubs {n_hubs}, tails {n_tails}, top-up vectors {n_top} "
          f"(hubs with a prefix miss: {n_prefix_miss}, hubs without a log: {n_nolog})")
    print(f"output: {args.outdir}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
