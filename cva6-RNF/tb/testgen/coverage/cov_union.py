#!/usr/bin/env python3
# Copyright (c) 2026 Customized Parallel Computing (CPC) Group, Tampere University
#
# SPDX-License-Identifier: Apache-2.0
"""Union of RN-F code coverage across separately compiled testbenches.

Questa does not merge instances of design units from different compiles
(IP testbench vs gem5 co-simulation), so this works on item-level reports:

    vcover report -details -all -multibitverbose -code bcestf <ucdb> > <txt>

Each item is keyed by its path relative to the RN-F top (rnf_cache_wrap):
  IP:     /rnf_ip_tb/u_dut/...
  cosim:  /tb_chi_system/u_rnf_wrap/RNF_GEN[<i>]/u_rnf/rnf_cache_wrap/...
          (all cores fold onto the same relative paths)
plus file/line/item (statements, branches, conditions, expressions), the
encoded state value (FSM) or node bit and direction (toggles).

The FIRST report is the reference: its items are the denominator (so its
exclusions apply), and an item counts as covered if any report hits it.
Items present only in other reports are counted and listed separately.

usage: cov_union.py [-v] <ref_details.txt> [<details.txt> ...]
"""
import re, sys
from collections import defaultdict

PREFIXES = [re.compile(r'^/rnf_ip_tb/u_dut(/|$)'),
            re.compile(r'^/tb_chi_system/u_rnf_wrap/RNF_GEN\[\d+\]/u_rnf/rnf_cache_wrap(/|$)')]

def rel(inst):
    for p in PREFIXES:
        m = p.match(inst)
        if m:
            return inst[m.end() - (1 if m.group(1) == '/' else 0):] or '/'
    return None

def cnt(s):
    return 0 if s.startswith('***') else int(s)

def expand(node):
    """'a[3-5]' -> a[3] a[4] a[5]; 'a[2]' / 'a' unchanged."""
    m = re.match(r'^(.*)\[(\d+)-(\d+)\]$', node)
    if not m:
        return [node]
    lo, hi = int(m.group(2)), int(m.group(3))
    step = 1 if hi >= lo else -1
    return [f'{m.group(1)}[{i}]' for i in range(lo, hi + step, step)]

def parse(path):
    """-> dict metric -> {key: hits}; conditions/expressions: key per input
    term, value = set of covered row polarities ('Y' = fully covered)."""
    items = defaultdict(dict)
    sec, r, fil = None, None, None
    br_line = None
    ce_key = None
    fsm, smap, in_trans = None, {}, None
    sec_re = re.compile(r'^(Statement|Branch|Condition|Expression|FSM|Toggle) Coverage for instance (\S+)')
    for ln in open(path, errors='replace'):
        m = sec_re.match(ln)
        if m:
            sec, r = m.group(1), rel(m.group(2))
            fil, br_line, ce_key, fsm, in_trans = None, None, None, None, None
            continue
        if ln.startswith('=== Instance:') or ln.startswith('==='):
            sec = None
            continue
        if sec is None or r is None:
            continue
        s = ln.strip()
        if s.startswith('File '):
            fil = s.split('/')[-1]
            continue
        if sec == 'Statement':
            p = s.split()
            if len(p) >= 3 and p[0].isdigit() and p[1].isdigit():
                k_=(r, fil, p[0], p[1]); items['s'][k_] = items['s'].get(k_, 0) + cnt(p[2])
        elif sec == 'Branch':
            p = s.split()
            if 'Count coming in to' in s:
                br_line = p[0]
            elif s.startswith('All False Count') or (len(p) >= 4 and p[1:4] == ['All', 'False', 'Count']):
                k_=(r, fil, br_line, 'AF'); items['b'][k_] = items['b'].get(k_, 0) + cnt(p[0])
            elif len(p) >= 3 and p[0].isdigit() and p[1].isdigit():
                k_=(r, fil, p[0], p[1]); items['b'][k_] = items['b'].get(k_, 0) + cnt(p[2])
        elif sec in ('Condition', 'Expression'):
            k = 'c' if sec == 'Condition' else 'e'
            m = re.match(r'^Line\s+(\d+)\s+Item\s+(\d+)\s+(.*)$', s)
            if m:
                ce_key = (r, fil, m.group(1), m.group(2), m.group(3))
                continue
            m = re.match(r'^(?:Condition|Expression) totals: (\d+) of (\d+) input terms? covered', s)
            if m and ce_key:
                h, n = int(m.group(1)), int(m.group(2))
                o_ = items[k + '_tot'].get(ce_key)
                items[k + '_tot'][ce_key] = (max(h, o_[0]) if o_ else h, n)
                continue
            m = re.match(r'^(.*\S)\s+([YN])(\s|$)', s)
            if m and ce_key and not s.startswith(('Row', 'Input', '---', 'Rows')):
                k_ = ce_key + (m.group(1),)
                if m.group(2) == 'Y' or k_ not in items[k]:
                    items[k][k_] = {'Y'} if m.group(2) == 'Y' else set()
                continue
            m = re.match(r'^Row\s+\d+:\s+(\S+)\s+(\S+)_([01])\s', s + ' ')
            if m and ce_key:
                term = (m.group(2))
                key = ce_key + (term,)
                if cnt(m.group(1)) > 0:
                    items[k + '_rows'].setdefault(key, set()).add(m.group(3))
        elif sec == 'FSM':
            if s.startswith('FSM_ID:'):
                fsm, smap, in_trans = s.split()[1], {}, None
                continue
            p = s.split()
            if s.startswith(('Covered States', 'Uncovered States')):
                in_trans = 'S'; continue
            if s.startswith(('Covered Transitions', 'Uncovered Transitions')):
                in_trans = 'T'; continue
            if s.startswith(('Summary', 'Enabled Coverage', 'State Value MapInfo', 'Excluded')):
                in_trans = 'X' if s.startswith('Excluded') else None
                continue
            if fsm and len(p) == 3 and p[0].isdigit() and p[1].startswith('st') and in_trans is None:
                smap[p[1]] = p[2]                      # MapInfo: line, name, value
            elif in_trans == 'S' and len(p) >= 1 and p[0].startswith('st'):
                v = smap.get(p[0], p[0])
                k_=(r, fsm, v); items['fs'][k_] = items['fs'].get(k_, 0) + (cnt(p[1]) if len(p) > 1 else 0)
            elif in_trans == 'T' and '->' in p:
                i = p.index('->'); a, b = p[i - 1], p[i + 1]
                h = cnt(p[2]) if len(p) > 5 else 0      # covered rows carry a hit count
                k_=(r, fsm, smap.get(a, a), smap.get(b, b)); items['ft'][k_] = items['ft'].get(k_, 0) + h
        elif sec == 'Toggle':
            p = s.split()
            if len(p) >= 4 and re.match(r'^[\d*]+$', p[-3].replace('*', '')) and p[-1].replace('.', '').isdigit():
                try:
                    c10, c01 = cnt(p[-3]), cnt(p[-2])
                except ValueError:
                    continue
                node = ' '.join(p[:-3])
                for b in expand(node):
                    for d_, c_ in (('10', c10), ('01', c01)):
                        items['t'][(r, b, d_)] = items['t'].get((r, b, d_), 0) + c_
    return items

def term_cov(itm, k):
    """per input term: set of hit polarities (covered terms -> {'0','1'})."""
    out = {}
    for key, v in itm.get(k, {}).items():
        out[key] = {'0', '1'} if v == {'Y'} else set()
    for key, rows in itm.get(k + '_rows', {}).items():
        out.setdefault(key, set()).update(rows)
    # items printed only with totals (fully covered): mark as covered items
    return out

def main():
    args = [a for a in sys.argv[1:] if a != '-v']
    verbose = '-v' in sys.argv
    reps = [parse(a) for a in args]
    ref = reps[0]
    names = {'s': 'Statements', 'b': 'Branches', 'c': 'Conditions', 'e': 'Expressions',
             'fs': 'FSM States', 'ft': 'FSM Transitions', 't': 'Toggles'}
    print(f"{'metric':<16} {'ref':>17} {'union':>17}   (+gain)   other-only items")
    for k in ('s', 'b', 'c', 'e', 'fs', 'ft', 't'):
        if k in ('c', 'e'):
            # denominator: terms of the reference; fully covered items (totals only)
            tot_ref = ref.get(k + '_tot', {})
            ref_terms = term_cov(ref, k)
            full_items = {ik for ik, (h, n) in tot_ref.items() if h == n}
            n_total = sum(n for (h, n) in tot_ref.values())
            ref_hit = sum(h for (h, n) in tot_ref.values())
            union_hit = ref_hit
            others = [(term_cov(o, k), o.get(k + '_tot', {})) for o in reps[1:]]
            for ik, (h, n) in tot_ref.items():
                if h == n:
                    continue
                terms = {tk: v for tk, v in ref_terms.items() if tk[:5] == ik}
                for tk, pol in terms.items():
                    if pol >= {'0', '1'}:
                        continue
                    got = set(pol)
                    for oterms, otot in others:
                        oh = otot.get(ik)
                        if oh and oh[0] == oh[1]:
                            got |= {'0', '1'}
                        got |= oterms.get(tk, set())
                    if got >= {'0', '1'}:
                        union_hit += 1
            only = 0
            for o in reps[1:]:
                only += sum(n for ik, (h, n) in o.get(k + '_tot', {}).items() if ik not in tot_ref)
            print(f"{names[k]:<16} {ref_hit:>7}/{n_total:<9} {union_hit:>7}/{n_total:<9} (+{union_hit-ref_hit:<5}) {only}")
            continue
        R = ref.get(k, {})
        hit_ref = sum(1 for v in R.values() if v > 0)
        union = {key for key, v in R.items() if v > 0}
        only = set()
        for o in reps[1:]:
            for key, v in o.get(k, {}).items():
                if key in R:
                    if v > 0:
                        union.add(key)
                else:
                    only.add(key)
        print(f"{names[k]:<16} {hit_ref:>7}/{len(R):<9} {len(union):>7}/{len(R):<9} (+{len(union)-hit_ref:<5}) {len(only)}")
        if verbose:
            gained = sorted(union - {key for key, v in R.items() if v > 0})
            for g in gained[:40]:
                print('    +', g)

if __name__ == '__main__':
    main()
