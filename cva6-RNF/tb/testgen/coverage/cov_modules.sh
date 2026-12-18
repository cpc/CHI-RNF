#!/usr/bin/env bash
# Copyright (c) 2026 Customized Parallel Computing (CPC) Group, Tampere University
#
# SPDX-License-Identifier: Apache-2.0
# Per-module / per-block RN-F code coverage from a merged UCDB, in the
# layout of testgen/gen_coverage_csv.sh (coverage_structural.csv /
# coverage_structural_blocks.csv), with the module names of the current
# RTL (rnf_* instead of l15_*).
#
# usage: cov_modules.sh <merged.ucdb> <out_prefix>
#   writes <out_prefix>_modules.csv, <out_prefix>_blocks.csv,
#   <out_prefix>_skipped.txt (design units not mapped to a block)
set -u
UCDB="$1"; OUT="$2"
VCOVER="${VCOVER:-vcover}"

"$VCOVER" report -code sbcet "$UCDB" 2>/dev/null | awk -v OUT_M="${OUT}_modules.csv" \
    -v OUT_B="${OUT}_blocks.csv" -v OUT_S="${OUT}_skipped.txt" '
/^=== Design Unit:/ { du=$4; sub(/^work\./,"",du); seen[du]=1 }
/^ *Statements/  { SB[du]=$2; SH[du]=$3 }
/^ *Branches/    { BB[du]=$2; BH[du]=$3 }
/^ *Conditions/  { CB[du]=$2; CH[du]=$3 }
/^ *Expressions/ { EB[du]=$2; EH[du]=$3 }
/^ *Toggles/     { TB[du]=$2; TH[du]=$3 }
function cell(h,t) { return (t>0) ? sprintf("%d,%d,%.2f",h,t,100.0*h/t) : ",," }
function cat(m) {
    if (m ~ /^rnf_link/)                                         return "chi_link"
    if (m ~ /^(rf_rnf_|sram_rnf_|bram_1rw)/)                     return "storage"
    if (m ~ /^(rnf_pipeline|rx_control|txreq_encoder|response_encoder|request_register|rnf_mshr|req_buffer|rsp_buffer|rx_buffer|rx_decoder|rnf_tx_activity|rnf_cache|rnf_cache_wrap)$/) return "rnf_core"
    return "SKIP"
}
function blk(m) {
    if (m ~ /^rnf_link/)                                         return "rnf_link"
    if (m ~ /^(req_buffer|rsp_buffer|rx_buffer|rx_decoder)$/)    return "buffers"
    if (m ~ /^(rnf_cache|rnf_cache_wrap)$/)                      return "rnf_top"
    if (m ~ /^(rf_rnf_|sram_rnf_|bram_1rw)/)                     return "storage"
    return m
}
END {
    hdr = "category,block,%s,stmt_hit,stmt_total,stmt_pct,branch_hit,branch_total,branch_pct,cond_hit,cond_total,cond_pct,expr_hit,expr_total,expr_pct,toggle_hit,toggle_total,toggle_pct"
    printf hdr "\n", "module" > OUT_M
    for (m in seen) {
        c = cat(m)
        if (c == "SKIP") { print m > OUT_S; continue }
        b = blk(m); bcat[b]=c; nmod[b]++
        SHb[b]+=SH[m]; SBb[b]+=SB[m]; BHb[b]+=BH[m]; BBb[b]+=BB[m]
        CHb[b]+=CH[m]; CBb[b]+=CB[m]; EHb[b]+=EH[m]; EBb[b]+=EB[m]
        THb[b]+=TH[m]; TBb[b]+=TB[m]
        n++; SHt+=SH[m]; SBt+=SB[m]; BHt+=BH[m]; BBt+=BB[m]
        CHt+=CH[m]; CBt+=CB[m]; EHt+=EH[m]; EBt+=EB[m]; THt+=TH[m]; TBt+=TB[m]
        printf "%s,%s,%s,%s,%s,%s,%s,%s\n", c, b, m, cell(SH[m],SB[m]), cell(BH[m],BB[m]),
               cell(CH[m],CB[m]), cell(EH[m],EB[m]), cell(TH[m],TB[m]) >> OUT_M
    }
    printf hdr "\n", "n_modules" > OUT_B
    for (b in SHb)
        printf "%s,%s,%d,%s,%s,%s,%s,%s\n", bcat[b], b, nmod[b], cell(SHb[b],SBb[b]),
               cell(BHb[b],BBb[b]), cell(CHb[b],CBb[b]), cell(EHb[b],EBb[b]), cell(THb[b],TBb[b]) >> OUT_B
    printf "zzz_TOTAL,ALL_DUT,%d,%s,%s,%s,%s,%s\n", n, cell(SHt,SBt), cell(BHt,BBt),
           cell(CHt,CBt), cell(EHt,EBt), cell(THt,TBt) >> OUT_B
}'
touch "${OUT}_skipped.txt"
for f in "${OUT}_modules.csv" "${OUT}_blocks.csv"; do
    { read -r h < "$f"; echo "$h"; tail -n +2 "$f" | sort -t, -k1,1 -k2,2 -k3,3; } \
        | sed 's/^zzz_TOTAL/TOTAL/' > "$f.tmp" && mv "$f.tmp" "$f"
done
