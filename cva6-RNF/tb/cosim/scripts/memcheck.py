#!/usr/bin/env python3
# Copyright (c) 2026 Customized Parallel Computing (CPC) Group, Tampere University
#
# SPDX-License-Identifier: Apache-2.0
"""Byte-level check of all harts' CVA6 commit traces against a memory model.

usage: memcheck.py <run dir> [lo-hi hex range] [--slack-ns N]

Replays every committed memory instruction of all harts in commit-time order
into a byte-addressed model (stores of any width, successful SCs, AMOs with the
computed new value) and flags loads (incl. LR and AMO old values) whose bytes
differ. A mismatch counts as real when the conflicting write is by the SAME
hart, or by another hart more than --slack-ns earlier (default 3000 ns).
Trace times are printed by CVA6 as "...ns" but are really ps.
LR/SC/AMO lines carry no PA field; their address is rs1's value (M-mode).
"""
import re, sys, glob

run = sys.argv[1]
lo, hi = 0x80000000, 0x80040000
slack = 3000
args = sys.argv[2:]
while args:
    a = args.pop(0)
    if a == '--slack-ns':
        slack = int(args.pop(0))
    else:
        lo, hi = (int(x, 16) for x in a.split('-'))

line_re = re.compile(r'^(\d+)ns\s+\d+\s+\w\s+([0-9a-f]+)\s+\d\s+[0-9a-f]+\s+(\S+)\s+(.*)$')
reg_re = re.compile(r'([a-z][a-z0-9]*)\s*:([0-9a-f]{16})')
W = {'b': 1, 'h': 2, 'w': 4, 'd': 8}

def width(o):
    if o.startswith(('lr.', 'sc.', 'amo')):
        return W[o.split('.')[1][0]]
    return W[o[1]]

ev = []
for f in sorted(glob.glob(f'{run}/trace_hart_[0-9].log')):
    hart = int(re.search(r'hart_(\d)\.log', f).group(1))
    for l in open(f):
        m = line_re.match(l)
        if not m:
            continue
        t, pc, op, rest = int(m.group(1)), m.group(2)[-8:], m.group(3), m.group(4)
        o = op[2:] if op.startswith('c.') else op
        atomic = o.startswith(('lr.', 'sc.', 'amo'))
        if not (atomic or (o[0] in 'ls' and 'PA:' in rest)):
            continue
        opnds = [x.strip() for x in re.split(r'[,()\s]+', rest.split(':')[0]) if x.strip()]
        regs = reg_re.findall(rest.split('VA:')[0])
        if atomic:
            hits = [int(v, 16) for r, v in regs if r == opnds[2]]
            if not hits:
                continue
            pa = hits[-1]
        else:
            pa = int(re.search(r'PA:\s*([0-9a-f]+)', rest).group(1), 16)
        if not (lo <= pa < hi):
            continue
        ev.append((t, hart, pc, o, pa, opnds, regs))
ev.sort(key=lambda e: (e[0], e[1]))

mem = {}
nbad = 0; shown = 0
def val_of(regs, name, nth=0):
    if name in ('zero', 'x0'):
        return 0
    hits = [int(v, 16) for r, v in regs if r == name]
    return hits[nth] if len(hits) > nth else None
def mask(v, n): return v & ((1 << (8 * n)) - 1)
def sx(v, n):
    v = mask(v, n); s = 1 << (8 * n - 1)
    return v - (1 << (8 * n)) if v & s else v

def check(t, h, pc, o, pa, n, got):
    global nbad, shown
    exp, srcs = 0, []
    for i in range(n):
        if pa + i not in mem:
            return
        b, sh, st, spc = mem[pa + i]
        exp |= b << (8 * i); srcs.append((sh, st, spc))
    if mask(got, n) == exp:
        return
    sh, st, spc = max(srcs, key=lambda s: s[1])
    if (sh == h) or (t - st > slack * 1000):
        nbad += 1
        if shown < 12:
            shown += 1
            print(f'{pa:#x} {t:>10}ns hart{h} {pc} {o:<9} got {mask(got,n):#x} exp {exp:#x} '
                  f'(last write hart{sh} @{st}ns pc {spc}){"  SAME-HART" if sh == h else ""}')

def write(pa, n, v, h, t, pc):
    for i in range(n):
        mem[pa + i] = ((v >> (8 * i)) & 0xff, h, t, pc)

for t, h, pc, o, pa, opnds, regs in ev:
    n = width(o)
    if o.startswith('lr.'):
        check(t, h, pc, o, pa, n, val_of(regs, opnds[0]) or 0)
    elif o.startswith('sc.'):
        rd, rs2 = opnds[0], opnds[1]
        res = val_of(regs, rd)
        v = val_of(regs, rs2, 1 if rs2 == rd else 0)
        if res == 0 and v is not None:
            write(pa, n, mask(v, n), h, t, pc)
    elif o.startswith('amo'):
        kind = o[3:].split('.')[0]
        rd, rs2 = opnds[0], opnds[1]
        v2 = val_of(regs, rs2, 1 if rs2 == rd and rd not in ('zero', 'x0') else 0)
        old = val_of(regs, rd) if rd not in ('zero', 'x0') else None
        if old is not None:
            check(t, h, pc, o, pa, n, old)
        else:
            if any(pa + i not in mem for i in range(n)):
                continue
            old = sum(mem[pa + i][0] << (8 * i) for i in range(n))
        if v2 is None:
            continue
        a, b = sx(old, n), sx(v2, n); ua, ub = mask(old, n), mask(v2, n)
        new = {'swap': ub, 'add': ua + ub, 'and': ua & ub, 'or': ua | ub, 'xor': ua ^ ub,
               'max': max(a, b), 'min': min(a, b), 'maxu': max(ua, ub), 'minu': min(ua, ub)}[kind]
        write(pa, n, mask(new, n), h, t, pc)
    elif o[0] == 's':
        v = val_of(regs, opnds[0])
        if v is not None:
            write(pa, n, mask(v, n), h, t, pc)
    else:
        v = val_of(regs, opnds[0])
        if v is not None:
            check(t, h, pc, o, pa, n, v)
print(f'{len(ev)} memory ops, {nbad} real stale/wrong loads (slack {slack} ns)')
