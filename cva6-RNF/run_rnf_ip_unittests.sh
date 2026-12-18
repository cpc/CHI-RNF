#!/bin/bash
## Run the directed RN-F unit tests in tb/rnf_ip_tb.sv (IP level, no CVA6).
##
## The IP-level counterpart of run_unittests.sh: the TB is compiled once and
## every test runs in its own vsim (+UNIT_TEST=<name>), so each one starts
## from a fresh reset.  A test PASSes only when the TB prints
## "[UNIT] <name> PASS" and the log has no Questa error/fatal.  A test that
## cannot apply at a data width prints "[UNIT] <name> SKIP (...)" instead.
##
## The CHI DAT width is chosen per run (-D, or $DW): the compiled library is
## optimised once per width into its own top (rnf_ip_tb_ut_opt_dw<N>, with
## vopt -G/rnf_ip_tb/CHIE_DATA_WIDTH_PARAM=<N>), and every test runs at
## every selected width.
##
## With -c the suite collects coverage: the TB is compiled with COVERAGE=1
## (code coverage + the rnf_coverage bind), every test saves its own UCDB
## (tagged with the test name), and the UCDBs of the passing tests are
## merged per width (plus one all-width merge when several widths run),
## with a text summary and an HTML report.
##
## Tests are defined in tb/rnf_ip_unit_tests.svh.

HERE="$(cd "$(dirname "$0")" && pwd)"
TB_DIR="$HERE/tb"
BUILD="$TB_DIR/questa_build"
LOG_DIR="${LOG_DIR:-$BUILD/unit_logs}"
COV_DIR="${COV_DIR:-$BUILD/unit_cov}"
COV_FLAGS="bcestf"          # code-coverage kinds, as COVERAGE=1 in tb/Makefile
OPT_BASE="rnf_ip_tb_ut_opt"
DW_SRC_DEFAULT=256          # CHIE_DATA_WIDTH_PARAM default in rnf_ip_tb.sv

QUESTA="${QUESTA:-${QUESTA_HOME:-}}"
# Questa tool: $QUESTA/bin/<tool>, else $QUESTA/<tool> (QUESTA pointing at the
# linux_x86_64 dir), else <tool> on PATH.
qtool() {
    if [[ -n "$QUESTA" && -x "$QUESTA/bin/$1" ]]; then echo "$QUESTA/bin/$1"
    elif [[ -n "$QUESTA" && -x "$QUESTA/$1" ]]; then echo "$QUESTA/$1"
    elif command -v "$1" >/dev/null 2>&1; then command -v "$1"
    else echo "[unit] cannot find '$1': set QUESTA or put Questa on PATH" >&2; exit 2
    fi
}
VSIM="$(qtool vsim)" || exit 2
VOPT="$(qtool vopt)" || exit 2

tests=""
widths="${DW:-$DW_SRC_DEFAULT}"
jobs=1
timeout_s=300
no_compile=0
list_only=0
wave_fail=0
wave_all=0
wave_do=""
simargs=""
coverage=0

function usage() {
    echo "Usage: $0 [options]"
    echo "Run the directed RN-F unit tests of tb/rnf_ip_tb.sv."
    echo ""
    echo "Options:"
    echo "  -t \"a b ...\"   Run only these tests (default: all)"
    echo "  -D \"w ...\"     CHI DAT widths to run at: 128, 256 and/or 512"
    echo "                 (default \$DW, else $DW_SRC_DEFAULT)"
    echo "  -l             List the available tests and exit"
    echo "  -j N           Run N simulations in parallel (default 1)"
    echo "  -T SECONDS     Wall-clock limit per test (default $timeout_s)"
    echo "  -n             Skip the compile step (reuse tb/questa_build)"
    echo "  -s \"ARGS\"      Extra vsim plusargs, e.g. \"+DBG_TRACE +RESP_DELAY=0\""
    echo "  -c             Collect coverage: compile with COVERAGE=1, save one UCDB per"
    echo "                 test and merge the passing ones (with -n the library must"
    echo "                 already be compiled with COVERAGE=1)"
    echo "  -w             Re-run each failing test in the GUI with waveforms"
    echo "  -W             Open every selected test in the GUI with waveforms"
    echo "                 (no batch run; use with -t to pick tests)"
    echo "  -d FILE        Wave .do file loaded in the GUI (default: tb/questa_build/"
    echo "                 rnf-ip-unitts.do if it exists)"
    echo "  -h             This help"
    echo ""
    echo "Environment: QUESTA=/path/to/questa (else vsim/vopt from PATH), DW=\"widths\"."
    echo "Logs: $LOG_DIR/dw<width>/<test>.log"
    echo "Coverage (-c): $COV_DIR/dw<width>/<test>.ucdb, merged into"
    echo "      $COV_DIR/rnf_ip_unit_dw<width>.ucdb (+ rnf_ip_unit_all.ucdb), HTML in"
    echo "      $COV_DIR/html_dw<width> (+ html_all)"
    echo ""
    echo "Example:"
    echo "      $0 -t \"readunique snpshared\" -s +DBG_TRACE"
    echo "      $0 -j 16 -D \"128 256 512\"       # whole suite at every width"
    echo "      $0 -n -W -t readunique -D 128    # waveform of one test at 128 bits"
    echo "      $0 -c -j 16                      # whole suite, merged coverage"
}

OPTIND=1
while getopts "t:D:lj:T:ns:wWd:ch" OPTION
do
    case $OPTION in
        t) tests="$OPTARG" ;;
        D) widths="$OPTARG" ;;
        l) list_only=1 ;;
        j) jobs="$OPTARG" ;;
        T) timeout_s="$OPTARG" ;;
        n) no_compile=1 ;;
        s) simargs="$OPTARG" ;;
        w) wave_fail=1 ;;
        W) wave_all=1 ;;
        d) wave_do="$OPTARG" ;;
        c) coverage=1 ;;
        h) usage; exit 0 ;;
        ?) echo "Unknown option -$OPTARG"; usage; exit 1 ;;
    esac
done
shift "$((OPTIND-1))"

widths=$(echo $widths)      # normalise whitespace
if [[ -z "$widths" ]]; then
    echo "[unit] no data width selected" >&2; exit 1
fi
for dw in $widths; do
    case "$dw" in
        128|256|512) ;;
        *) echo "[unit] unsupported CHI data width '$dw' (use 128, 256 or 512)" >&2; exit 1 ;;
    esac
done

opt_top() { echo "${OPT_BASE}_dw$1"; }

# ── GUI run of one test, with waveforms ──────────────────────────────
# -onfinish stop: the test ends with $finish; stop there and keep the
# waveform open instead of asking to quit.
if [[ -z "$wave_do" && -f "$BUILD/rnf-ip-unitts.do" ]]; then
    wave_do="$BUILD/rnf-ip-unitts.do"
fi
open_gui() {
    local t="$1" dw="$2"
    local load_wave=""
    if [[ -n "$wave_do" ]]; then
        load_wave="do $(realpath "$wave_do");"
    fi
    echo "[unit] opening $t (DW=$dw) in the GUI ..."
    (cd "$BUILD" && "$VSIM" -t 10ps -suppress 3009 -onfinish stop "work.$(opt_top "$dw")" \
        +UNIT_TEST="$t" $simargs \
        -do "log -r /*; do ../rnf_ip_log_mems.do; $load_wave run -all; wave zoom full")
}

# ── Compile once ─────────────────────────────────────────────────────
if [[ $no_compile -eq 0 ]]; then
    cov_make=""
    [[ $coverage -eq 1 ]] && cov_make="COVERAGE=1"
    echo "[unit] compiling (make $cov_make rnf-ip-compile) ..."
    mkdir -p "$BUILD"
    (cd "$TB_DIR" && make $cov_make rnf-ip-compile > "$BUILD/unit_compile.log" 2>&1) || {
        echo "[unit] compile FAILED, see $BUILD/unit_compile.log"
        exit 1
    }
fi
if [[ ! -d "$BUILD/work" ]]; then
    echo "[unit] no compiled library in $BUILD -- run without -n" >&2
    exit 1
fi
# -c -n: the reused library must hold the coverage bind (COVERAGE=1 compile).
if [[ $coverage -eq 1 && $no_compile -eq 1 ]]; then
    VDIR="$(qtool vdir)" || exit 2
    if ! (cd "$BUILD" && "$VDIR" -lib work 2>/dev/null) | grep -qw rnf_coverage; then
        echo "[unit] -c with -n: tb/questa_build/work was not compiled with COVERAGE=1" \
             "(no rnf_coverage module) -- run without -n" >&2
        exit 1
    fi
fi

# ── Optimise once per width ──────────────────────────────────────────
# vopt only warns (vopt-3040) when the -G parameter does not exist, and
# then builds the source default.  A width other than the default must
# really take effect, so that warning is fatal for it.
for dw in $widths; do
    top=$(opt_top "$dw")
    vlog_f="$BUILD/vopt_unit_dw$dw.log"
    cov_vopt=""
    [[ $coverage -eq 1 ]] && cov_vopt="+cover=$COV_FLAGS"
    echo "[unit] optimising ($top, CHIE_DATA_WIDTH_PARAM=$dw${cov_vopt:+, $cov_vopt}) ..."
    (cd "$BUILD" && "$VOPT" +acc $cov_vopt -G/rnf_ip_tb/CHIE_DATA_WIDTH_PARAM="$dw" \
        -o "$top" work.rnf_ip_tb > "$vlog_f" 2>&1) || {
        echo "[unit] vopt FAILED, see $vlog_f"
        exit 1
    }
    if grep -q 'vopt-3040' "$vlog_f"; then
        if [[ "$dw" != "$DW_SRC_DEFAULT" ]]; then
            echo "[unit] rnf_ip_tb has no CHIE_DATA_WIDTH_PARAM parameter, so DW=$dw" \
                 "cannot be set (see $vlog_f)" >&2
            exit 1
        fi
        echo "[unit]   (rnf_ip_tb has no width parameter; using its built-in $DW_SRC_DEFAULT)"
    fi
done

# ── Test list (single source of truth: the TB itself) ────────────────
first_dw=${widths%% *}
all_tests=$(cd "$BUILD" && "$VSIM" -c -suppress 3009 "work.$(opt_top "$first_dw")" +UNIT_TEST=list \
                -do "run -all; quit -f;" 2>&1 | sed -n 's/.*\[UNIT_LIST\] \([A-Za-z0-9_]*\).*/\1/p')
if [[ -z "$all_tests" ]]; then
    echo "[unit] could not get the test list from the TB" >&2
    exit 1
fi
if [[ $list_only -eq 1 ]]; then
    echo "$all_tests"
    exit 0
fi
if [[ -z "$tests" ]]; then
    tests="$all_tests"
fi

if [[ $wave_all -eq 1 ]]; then
    for dw in $widths; do
        for t in $tests; do open_gui "$t" "$dw"; done
    done
    exit 0
fi

for dw in $widths; do
    mkdir -p "$LOG_DIR/dw$dw"
    rm -f "$LOG_DIR/dw$dw"/*.result
    if [[ $coverage -eq 1 ]]; then
        mkdir -p "$COV_DIR/dw$dw"
        rm -f "$COV_DIR/dw$dw"/*.ucdb
    fi
done

# ── One test at one width ────────────────────────────────────────────
run_one() {
    local dw="$1" t="$2"
    local log="$LOG_DIR/dw$dw/$t.log"
    local res="$LOG_DIR/dw$dw/$t.result"
    # Coverage: -onfinish stop keeps the TB's $finish from ending vsim
    # before the UCDB is saved.
    local cov_arg="" cov_save=""
    if [[ $coverage -eq 1 ]]; then
        cov_arg="-coverage -onfinish stop"
        cov_save="coverage save -testname ${t}_dw$dw $COV_DIR/dw$dw/$t.ucdb;"
    fi
    (cd "$BUILD" && timeout --kill-after=5s "${timeout_s}s" \
        "$VSIM" -c -t 10ps -suppress 3009 -suppress 12110 $cov_arg "work.${OPT_BASE}_dw$dw" \
            +UNIT_TEST="$t" $simargs \
            -do "run -all; $cov_save quit -f;" > "$log" 2>&1)
    local rc=$?
    if [[ $rc -eq 124 || $rc -eq 137 ]]; then
        echo "TIMEOUT" > "$res"
    elif grep -qE '^# \*\* (Error|Fatal)' "$log"; then
        echo "FAIL" > "$res"
    elif grep -q "\[UNIT\] $t PASS" "$log"; then
        echo "PASS" > "$res"
    elif grep -q "\[UNIT\] $t SKIP" "$log"; then
        echo "SKIP" > "$res"
    else
        echo "FAIL" > "$res"
    fi
}
export -f run_one
export BUILD LOG_DIR OPT_BASE VSIM timeout_s simargs coverage COV_DIR

n_tests=$(echo $tests | wc -w)
n_widths=$(echo $widths | wc -w)
echo "[unit] running $n_tests test(s) at DW=\"$widths\" ($((n_tests * n_widths)) runs)," \
     "$jobs in parallel, logs in $LOG_DIR/dw<width>"
for dw in $widths; do
    for t in $tests; do echo "$dw $t"; done
done | xargs -P "$jobs" -L 1 bash -c 'run_one "$@"' _

# ── Summary: one row per test, one column per width ──────────────────
pass=0; fail=0; tout=0; skip=0
failed=""           # "dw:test" pairs
skipped=""
echo ""
echo "######################################"
printf "  %-24s" "test"
for dw in $widths; do printf " %-8s" "DW=$dw"; done
echo ""
for t in $tests; do
    printf "  %-24s" "$t"
    for dw in $widths; do
        r=$(cat "$LOG_DIR/dw$dw/$t.result" 2>/dev/null || echo "FAIL")
        printf " %-8s" "$r"
        case "$r" in
            PASS)    pass=$((pass+1)) ;;
            SKIP)    skip=$((skip+1)); skipped="$skipped $dw:$t" ;;
            TIMEOUT) tout=$((tout+1)); failed="$failed $dw:$t" ;;
            *)       fail=$((fail+1)); failed="$failed $dw:$t" ;;
        esac
    done
    echo ""
done
# Why a test was skipped, and why one failed (failed checks, Questa errors).
for f in $skipped; do
    dw=${f%%:*}; t=${f#*:}
    echo "  -- $t (DW=$dw) skipped:" \
         "$(sed -n "s/.*\[UNIT\] $t SKIP (\(.*\))\s*$/\1/p" "$LOG_DIR/dw$dw/$t.log" | head -1)"
done
for f in $failed; do
    dw=${f%%:*}; t=${f#*:}
    echo "  -- $t (DW=$dw): $LOG_DIR/dw$dw/$t.log"
    grep -E '\[UNIT\] CHECK FAILED|^# \*\* (Error|Fatal)|\[UNIT\] .* FAIL' "$LOG_DIR/dw$dw/$t.log" \
        | head -8 | sed 's/^/        /'
done
echo "######################################"
echo "  PASS $pass   FAIL $fail   TIMEOUT $tout   SKIP $skip"
echo "######################################"

# ── Coverage: merge the UCDBs of the passing tests ───────────────────
# Failing / timed-out tests are left out of the merge (their UCDBs stay
# in $COV_DIR/dw<width>); skipped tests ran next to nothing and are
# left out too.
cov_rc=0
if [[ $coverage -eq 1 ]]; then
    VCOVER="$(qtool vcover)" || exit 2
    merge_cov() {       # merge_cov <name> <ucdb...>
        local name="$1"; shift
        local out="$COV_DIR/$name.ucdb" html="$COV_DIR/html_${name#rnf_ip_unit_}"
        if (( $# == 0 )); then
            echo "[unit] coverage $name: no UCDB of a passing test to merge"
            cov_rc=1; return
        fi
        "$VCOVER" merge -out "$out" "$@" > "$COV_DIR/$name.merge.log" 2>&1 || {
            echo "[unit] coverage merge FAILED, see $COV_DIR/$name.merge.log"
            cov_rc=1; return
        }
        "$VCOVER" report -summary "$out" > "$COV_DIR/$name.summary.txt" 2>&1
        rm -rf "$html"
        "$VCOVER" report -html -details -output "$html" "$out" \
            > "$COV_DIR/$name.html.log" 2>&1 \
            || echo "[unit] HTML report FAILED, see $COV_DIR/$name.html.log"
        echo ""
        echo "[unit] coverage $name: $# test UCDB(s) -> $out"
        echo "[unit]   summary $COV_DIR/$name.summary.txt, HTML $html/index.html"
        sed -n '/Enabled Coverage/,/^Total coverage/p' "$COV_DIR/$name.summary.txt" | sed 's/^/  /'
    }
    all_ucdbs=()
    for dw in $widths; do
        ucdbs=()
        for t in $tests; do
            r=$(cat "$LOG_DIR/dw$dw/$t.result" 2>/dev/null)
            u="$COV_DIR/dw$dw/$t.ucdb"
            if [[ "$r" == PASS ]]; then
                if [[ -f "$u" ]]; then ucdbs+=("$u")
                else echo "[unit] $t (DW=$dw) passed but saved no UCDB"; cov_rc=1
                fi
            fi
        done
        merge_cov "rnf_ip_unit_dw$dw" "${ucdbs[@]}"
        all_ucdbs+=("${ucdbs[@]}")
    done
    # Several widths: one more merge over all of them.
    if (( n_widths > 1 )); then
        merge_cov "rnf_ip_unit_all" "${all_ucdbs[@]}"
    fi
fi

if [[ $wave_fail -eq 1 && -n "$failed" ]]; then
    for f in $failed; do open_gui "${f#*:}" "${f%%:*}"; done
fi

[[ $fail -eq 0 && $tout -eq 0 && $cov_rc -eq 0 ]]
