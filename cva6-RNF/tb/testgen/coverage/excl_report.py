#!/usr/bin/env python3
# Copyright (c) 2026 Customized Parallel Computing (CPC) Group, Tampere University
#
# SPDX-License-Identifier: Apache-2.0
"""RN-F code coverage with the re-derived exclusions (excl_spec.tsv).

Items (statements, branches, condition/expression input terms) on an
excluded line are removed from the denominator only if UNCOVERED in the
coverage being reported (never remove a covered item);
covered items inside an exclusion range are listed as warnings.

usage: excl_report.py <excl_spec.tsv> <ip_details.txt> <cosim_details.txt> [<more cosim details> ...]

Details files = `vcover report -details -all -multibitverbose -code bcestf <ucdb>`;
several cosim reports (e.g. one per core count) are unioned.  The spec's line
numbers are for the RTL of the commit that holds it (see README.md).
"""
import os, sys, tempfile
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cov_union as cu

if len(sys.argv) < 4:
    sys.exit(__doc__)
spec_p, ip_p = sys.argv[1:3]
co_ps = sys.argv[3:]
if len(co_ps) == 1:
    co_p = co_ps[0]
else:   # cov_union.parse sums duplicate keys, so a concatenation is the union
    tmp = tempfile.NamedTemporaryFile('w', suffix='.txt', delete=False)
    for p in co_ps:
        tmp.write(open(p, errors='replace').read())
    tmp.close()
    co_p = tmp.name
spec = []   # (class, file, lo, hi, reason)
for ln in open(spec_p):
    if ln.startswith('#') or not ln.strip():
        continue
    c, f, rng, why = ln.rstrip('\n').split('\t')
    lo, _, hi = rng.partition('-')
    spec.append((c, f, int(lo), int(hi or lo), why))

def excl_class(f, line):
    for c, sf, lo, hi, _ in spec:
        if sf == f and lo <= int(line) <= hi:
            return c
    return None

ip, co = cu.parse(ip_p), cu.parse(co_p)

def sb_items(rep, k):
    return rep.get(k, {})

def ce_terms(rep, k):
    """{(rel,file,line,item,expr,term): covered_bool} incl. fully covered items."""
    out = {}
    terms = cu.term_cov(rep, k)
    for ik, (h, n) in rep.get(k + '_tot', {}).items():
        ts = {tk: v for tk, v in terms.items() if tk[:5] == ik}
        if h == n:
            if ts:
                for tk in ts: out[tk] = True
            else:
                for i in range(n): out[ik + (f'#{i}',)] = True
        else:
            for tk, pol in ts.items():
                out[tk] = pol >= {'0', '1'}
            # terms not listed individually (should not happen) -> count as missing
            for i in range(n - len(ts)): out[ik + (f'#{i}',)] = False
    return out

def union_hit(k, key, ipv):
    """covered in IP or cosim?"""
    if k in ('s', 'b'):
        return ipv > 0 or co.get(k, {}).get(key, 0) > 0
    return ipv

def compute(with_cosim, classes):
    res, warn = {}, []
    co_terms = {k: ce_terms(co, k) for k in ('c', 'e')}
    for k in ('s', 'b', 'c', 'e'):
        items = sb_items(ip, k) if k in ('s', 'b') else ce_terms(ip, k)
        tot = hit = ex = 0
        for key, v in items.items():
            if k in ('s', 'b'):
                h = v > 0 or (with_cosim and co.get(k, {}).get(key, 0) > 0)
            else:
                h = v
                if with_cosim and not h:
                    ck = co_terms[k].get(key)
                    ik = key[:5]
                    # cosim covers the term, or the whole cosim item is covered
                    h = bool(ck) or (co.get(k + '_tot', {}).get(ik, (0, 1))[0] == co.get(k + '_tot', {}).get(ik, (0, 1))[1])
            f, line = key[1], key[2] if k in ('s', 'b') else key[2]
            c = excl_class(f, line) if str(line).isdigit() else None
            if c in classes:
                if not h:
                    ex += 1; continue
                warn.append((k, key))
            tot += 1; hit += h
        res[k] = (hit, tot, ex)
    return res, warn

names = {'s': 'Statements', 'b': 'Branches', 'c': 'Conditions', 'e': 'Expressions'}
rows = [('IP alone, no exclusions', False, set()),
        ('IP alone, excl A', False, {'A'}),
        ('IP alone, excl A+B', False, {'A', 'B'}),
        ('IP + cosim, no exclusions', True, set()),
        ('IP + cosim, excl A', True, {'A'}),
        ('IP + cosim, excl A+B', True, {'A', 'B'})]
print(f"{'':<28}" + ''.join(f"{names[k]:>24}" for k in 'sbce'))
allwarn = set()
for title, wc, cls in rows:
    r, w = compute(wc, cls)
    allwarn |= set(w)
    print(f"{title:<28}" + ''.join(f"{100*r[k][0]/r[k][1]:7.2f}% {r[k][0]:>5}/{r[k][1]:<5}(-{r[k][2]:<3})" for k in 'sbce'))
if allwarn:
    print('\ncovered items inside exclusion ranges (kept counted):')
    for k, key in sorted(allwarn, key=lambda x: (x[1][1], int(x[1][2]))):
        print('  ', names[k], key[1], key[2], key[3] if len(key) > 3 else '')

# ── per-block table (Fig. 5 layout, blocks as in cov_modules.sh) ──────────────
def block(rel):
    leaf = rel.rstrip('/').split('/')[-1] if rel != '/' else ''
    if '/rnf_link' in rel: return 'rnf_link'
    m = {'pipeline': 'rnf_pipeline', 'rx_control': 'rx_control', 'request_register': 'request_register',
         'txreq_encoder': 'txreq_encoder', 'response_encoder': 'response_encoder', 'mshr': 'rnf_mshr',
         'req_buffer': 'buffers', 'rx_buffer': 'buffers', 'rx_decoder': 'buffers', 'rsp_buffer': 'buffers',
         'rnf_tx_activity': 'rnf_tx_activity', 'rnf_cache': 'rnf_top', '': 'rnf_top'}
    return m.get(leaf, 'storage')

def per_block(with_cosim, classes):
    from collections import defaultdict
    agg = defaultdict(lambda: {k: [0, 0] for k in 'sbce'})
    co_terms = {k: ce_terms(co, k) for k in ('c', 'e')}
    for k in 'sbce':
        items = ip.get(k, {}) if k in 'sb' else ce_terms(ip, k)
        for key, v in items.items():
            if k in 'sb':
                h = v > 0 or (with_cosim and co.get(k, {}).get(key, 0) > 0)
            else:
                h = v
                if with_cosim and not h:
                    ik = key[:5]; t = co.get(k + '_tot', {}).get(ik)
                    h = bool(co_terms[k].get(key)) or bool(t and t[0] == t[1])
            c = excl_class(key[1], key[2]) if str(key[2]).isdigit() else None
            if c in classes and not h:
                continue
            a = agg[block(key[0])][k]; a[0] += 1; a[1] += h
    return agg

for title, wc in (('IP alone', False), ('IP + cosim', True)):
    agg = per_block(wc, {'A', 'B'})
    print(f'\nper block, {title}, excl A+B   (hit/total pct)')
    print(f"{'block':<18}" + ''.join(f"{names[k]:>22}" for k in 'sbce'))
    for b in sorted(agg):
        print(f"{b:<18}" + ''.join(
            (f"{agg[b][k][1]:>6}/{agg[b][k][0]:<6}{100*agg[b][k][1]/agg[b][k][0]:6.1f}%" if agg[b][k][0] else f"{'-':>22}") + '  '
            for k in 'sbce'))
