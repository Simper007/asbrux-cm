#!/usr/bin/env bash
#
# Runtime GUI smoke test for the file-transfer window (PACFileTransferUI, C22).
#
# The probe (t/gui/filetransfer_probe.pl) builds the REAL two-panel window via
# PACFileTransferUI->open_for against a stub config / stub main object and a
# MOCK transfer manager, then drives the lifecycle in-process and prints one
# machine-readable CHECK marker per assertion (the wizard-probe pattern; this
# driver only asserts on the markers - no xdotool input is needed because the
# scenario never injects X input; the Escape-guard check drives the key
# handler directly with a stand-in event).  A stalled probe run (a blocking X
# poll inside a window teardown - a WSLg compositor flake reproduced on
# unmodified HEAD too) is retried up to PROBE_MAX_ATTEMPTS times; only the
# last attempt's log is asserted on.  Coverage (TODO.md, F4 "gap in the
# headless suite"): window creation + the pre-auth 'Connecting...' surface,
# the real 50 ms pump timer under the main loop, the _apply_event transitions
# on real widgets (status bar, progress bar, store fill), the MINOR-7 fatal
# reason guard, Refresh recovery, the C3 editable path bars (Entry tab-chain,
# Enter navigation with commit/revert, Escape revert with focus pull-out),
# the idle/busy close lifecycle (exact
# cancel/shutdown call order, pump-source removal, auth wipe, idempotent
# _destroy) and the shutdown_all sweep.
#
# Usage:
#   t/gui/test_file_transfer_smoke.sh
#
# Environment:
#   KEEP=1              keep the temporary work directory (log)
#   ASBRU_TEST_DIR=DIR  use DIR for the cfg/, logs/ and home/ subdirectories;
#                       only subdirectories created by this run are removed
#
# Requires: Linux, DISPLAY (X11/Xwayland), perl with Gtk3.  No D-Bus session,
# no sftp child, no keyring and no real configuration is touched: the mock
# manager stands in for PACFileTransfer and the auth chain is stubbed.
#
# shellcheck policy: as in test_import_wizard.sh - shellcheck is not
# installable in the WSL ALT test environment, disable directives carry a
# one-line rationale where the pattern is certainly safe.
set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
PROBE=$ROOT/t/gui/filetransfer_probe.pl

die() { echo "ERROR: $*" >&2; exit 1; }

command -v perl >/dev/null 2>&1 || die "perl not found"
[ -n "${DISPLAY:-}" ] || die "DISPLAY is not set (X11 or Xwayland is required)"
perl -MGtk3 -e 1 2>/dev/null || die "Perl module Gtk3 not found"
# Force the X11 backend before the preflight loads the module under test, so
# a Wayland session cannot make the preflight initialise the wrong backend
# (test_import_wizard.sh lesson).
export GDK_BACKEND=x11
# No accessibility bus: the C22 test rule forbids attaching to the real
# session bus (at-spi would try to register every widget).
export GTK_A11Y=none
# Load the module under test with the project include paths: a missing
# transitive dependency would otherwise surface as a mysterious probe failure.
# The loader's own error is shown when the load fails; on success it is
# discarded - the preflight runs before ASBRU_CFG is set, so PACUtils emits
# benign load-time warnings that would pollute every green run's log.
if ! PREFLIGHT_ERR=$(perl -I"$ROOT/lib" -I"$ROOT/lib/ex" -I"$ROOT/lib/edit" -e 'require PACFileTransferUI' 2>&1); then
    [ -n "$PREFLIGHT_ERR" ] && printf '%s\n' "$PREFLIGHT_ERR" >&2
    die "cannot load PACFileTransferUI (see the loader error above)"
fi
[ -f "$PROBE" ] || die "missing $PROBE"

OWN_WORK=0
OWN_CFG=0
OWN_LOGS=0
OWN_HOME=0
if [ -n "${ASBRU_TEST_DIR:-}" ]; then
    WORK=$ASBRU_TEST_DIR
    mkdir -p "$WORK" || die "cannot create $WORK"
else
    WORK=$(mktemp -d "${TMPDIR:-/tmp}/asbrux-filetransfer.XXXXXX") || die "mktemp failed"
    OWN_WORK=1
fi
CFG=$WORK/cfg
LOGS=$WORK/logs
HOME_DIR=$WORK/home
[ -e "$CFG" ] || OWN_CFG=1
[ -e "$LOGS" ] || OWN_LOGS=1
[ -e "$HOME_DIR" ] || OWN_HOME=1
mkdir -p "$CFG" "$LOGS" "$HOME_DIR" || die "cannot create test directories"

# Hermetic HOME for the probe: the window's local panel starts there, and GTK
# must never touch the user's recent-files list.  Cookie-auth X setups read
# ~/.Xauthority, so give the probe a copy; WSLg authenticates via
# XDG_RUNTIME_DIR and needs nothing.
if [ -n "${HOME:-}" ] && [ -f "$HOME/.Xauthority" ]; then
    cp -f "$HOME/.Xauthority" "$HOME_DIR/.Xauthority" 2>/dev/null || true
fi

# Fixed, predictable UI language; isolated config dir (the probe stubs the
# config object anyway, PACUtils still reads ASBRU_CFG at load time).  The
# probe pins the locale to C itself, so the English msgid assertions hold no
# matter which catalogs are present.
export ASBRU_CFG="$CFG"
export ASBRU_LANGUAGE=en
unset LANGUAGE ASBRU_UI_LANG
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

PROBE_PID=
LOG=
RC=1
FAILS=0
PROBE_STALL_SECS=120       # a stall detector, not a budget (see launch_and_wait)
PROBE_MAX_ATTEMPTS=3       # WSLg teardown-stall retries (bisect 2027-01-01)

is_running() {
    local pid=$1 state
    [ -n "$pid" ] || return 1
    [ -r "/proc/$pid/stat" ] || return 1
    state=$(awk '{print $3}' "/proc/$pid/stat" 2>/dev/null) || return 1
    [ "$state" != Z ]
}

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

cleanup() {
    if [ -n "$PROBE_PID" ]; then
        if is_running "$PROBE_PID"; then
            kill -TERM "$PROBE_PID" 2>/dev/null || true
            local deadline=$((SECONDS + 3))
            while is_running "$PROBE_PID" && [ "$SECONDS" -lt "$deadline" ]; do
                sleep 0.2
            done
            if is_running "$PROBE_PID"; then
                kill -KILL "$PROBE_PID" 2>/dev/null || true
            fi
        fi
        # Reap unconditionally: a probe that already exited would otherwise
        # linger as a zombie until this shell exits (test_import_wizard.sh).
        wait "$PROBE_PID" 2>/dev/null || true
        PROBE_PID=
    fi
    if [ "${KEEP:-0}" = 1 ]; then
        echo "Work directory kept: $WORK"
    elif [ "$OWN_WORK" = 1 ]; then
        rm -rf "$WORK"
    else
        # ASBRU_TEST_DIR belongs to the caller: remove only subdirectories
        # this run created, never the directory itself.
        [ "$OWN_CFG" = 1 ] && rm -rf "$CFG"
        [ "$OWN_LOGS" = 1 ] && rm -rf "$LOGS"
        [ "$OWN_HOME" = 1 ] && rm -rf "$HOME_DIR"
    fi
}
trap cleanup EXIT

# --- probe lifecycle ----------------------------------------------------------

# One probe run: 0 when the probe exited on its own (RC holds its exit
# status), 1 when it stalled (killed, RC=124).  No assertions in here - the
# caller decides what a stalled attempt means.
run_probe_once() {
    LOG=$LOGS/probe.out
    # Truncate (not append): a reused ASBRU_TEST_DIR must never inherit the
    # previous run's CHECK markers - one stale line would satisfy an assertion
    # and hide a regression (test_import_wizard.sh review M1 lesson).
    : > "$LOG" || die "cannot write $LOG"
    # HOME override is a simple-command prefix: bash forks once and $! stays
    # the perl PID (test_import_wizard.sh lesson).
    HOME="$HOME_DIR" perl "$PROBE" >"$LOG" 2>&1 </dev/null &
    PROBE_PID=$!
    # The scenario is fully in-process; its bounded spins add up to well under
    # a minute, so the stall window is a detector, not a budget.
    local deadline=$((SECONDS + PROBE_STALL_SECS))
    while is_running "$PROBE_PID" && [ "$SECONDS" -lt "$deadline" ]; do
        sleep 0.2
    done
    if is_running "$PROBE_PID"; then
        kill -KILL "$PROBE_PID" 2>/dev/null || true
        wait "$PROBE_PID" 2>/dev/null || true
        PROBE_PID=
        RC=124
        return 1
    fi
    wait "$PROBE_PID" 2>/dev/null
    RC=$?
    PROBE_PID=
    return 0
}

# WSLg stall guard (bisect 2027-01-01): an occasional run parks inside a
# blocking X poll while a window is torn down - reproduced on UNMODIFIED HEAD
# as well (the old probe, same busy-close check), so the compositor is the
# flaky party, not the code under test.  A stalled attempt proves nothing
# about the scenario, so retry; the LAST attempt's log is what the assertions
# read, and a real regression stalls every attempt and still fails the gate.
launch_and_wait() {
    local attempt=1
    while :; do
        if run_probe_once; then
            return 0
        fi
        if [ "$attempt" -ge "$PROBE_MAX_ATTEMPTS" ]; then
            fail "probe did not finish within ${PROBE_STALL_SECS}s (all $PROBE_MAX_ATTEMPTS attempts stalled)"
            return 1
        fi
        echo "probe stalled (attempt $attempt/$PROBE_MAX_ATTEMPTS), retrying..."
        attempt=$((attempt + 1))
    done
}

# --- assertions ---------------------------------------------------------------

# Every check the probe must run, in scenario order.  A missing marker is a
# failure even when the probe exited 0 (a scenario skipped silently must not
# pass).
CHECK_IDS=(
    open_for_returns_live_window
    initial_sensitivity_all_live
    preauth_status_and_sensitivity
    pump_and_browse_started
    pump_ticks_under_real_main_loop
    window_visible
    settled_sensitivity_after_ls
    phase_init_status
    phase_connecting_status
    phase_ready_status
    request_start_activates
    phase_transferring_status
    progress_text_and_fraction
    request_done_settles
    request_done_reports_failures
    queued_counter_arithmetic
    fatal_blocks_and_keeps_reason
    fatal_logs_technical_detail
    fatal_resets_progress_and_shows_reason
    phase_init_clears_fatal_guard
    refresh_clears_fatal_block
    ls_done_fills_panel
    ls_done_windows_names_no_unsafe_warning
    path_bars_are_focusable_entries
    local_enter_navigates_and_reverts
    remote_enter_navigates_and_reverts
    escape_reverts_focused_path_bars
    cancelled_event_status
    idle_close_paints_and_destroys
    pump_frozen_after_destroy
    destroy_is_idempotent
    busy_close_declined_stays_open
    busy_close_confirmed_cancels
    shutdown_all_sweeps_registry
    no_modals_on_happy_paths
)

assert_checks() {
    local id line
    for id in "${CHECK_IDS[@]}"; do
        line=$(grep -E "^CHECK id=$id " "$LOG" 2>/dev/null | tail -n 1)
        if [ -n "$line" ] && printf '%s' "$line" | grep -q ' result=ok'; then
            pass "check $id"
        else
            fail "check $id"
            if [ -n "$line" ]; then
                echo "       $line"
            else
                echo "       (marker missing)"
            fi
        fi
    done
}

final_log_checks() {
    if grep -q 'PROBE_ERROR' "$LOG" 2>/dev/null; then
        fail "probe never died with PROBE_ERROR"
    else
        pass "probe did not die with PROBE_ERROR"
    fi
    if grep -q '^PROBE_DONE rc=0$' "$LOG" 2>/dev/null; then
        pass "probe reported PROBE_DONE rc=0"
    else
        fail "probe did not report PROBE_DONE rc=0"
    fi
    if [ "$RC" -eq 0 ]; then
        pass "probe exit status 0"
    else
        fail "probe exit status $RC"
    fi
    if grep -q 'Gtk-CRITICAL' "$LOG" 2>/dev/null; then
        fail "no Gtk-CRITICAL in the probe log"
        grep 'Gtk-CRITICAL' "$LOG" | sort -u | head -n 5
    else
        pass "no Gtk-CRITICAL in the probe log"
    fi
    # Surface other GTK/runtime warnings for visibility (not fatal).
    grep -E 'Gtk-WARNING|WARN:' "$LOG" 2>/dev/null | sort -u | head -n 10 || true
    # Surface perl warnings the same way - they used to scroll by unnoticed.
    # Whitelist: the PACUtils.pm:833 CFG_DIR load-time warning is pre-existing
    # noise (the t/lib suite prints it too).
    grep -E 'used only once|Use of uninitialized|Can.t locate|Odd number|Wide character|Malformed|Deep recursion|isn.t numeric|Ambiguous' "$LOG" 2>/dev/null \
        | grep -vF 'PACUtils.pm line 833' \
        | sort -u | head -n 10 || true
}

dump_log() {
    echo "--- $LOG (tail) ---"
    tail -n 30 "$LOG" 2>/dev/null || true
}

echo "Repository: $ROOT"
echo "Work dir:    $WORK"

launch_and_wait || true
assert_checks
final_log_checks

if [ "$FAILS" -gt 0 ]; then
    dump_log
    echo "File transfer smoke tests: $FAILS failure(s)"
    exit 1
fi
echo "File transfer smoke tests: all checks passed"
exit 0