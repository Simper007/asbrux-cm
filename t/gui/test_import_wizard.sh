#!/usr/bin/env bash
#
# Runtime GUI regression test for the import wizard (PACImportWizard, B9).
#
# Drives the REAL wizard dialog (t/gui/wizard_probe.pl hosts it against stub
# PACConfig/PACMain objects - no real configuration or import is touched)
# with xdotool: keyboard navigation, mouse clicks on the action buttons,
# the nested file chooser and the _wMessage error dialog.  The probe prints
# STATE/WIDGET/PAGE_LABEL/STUB_* markers on its log; this script asserts on
# them, the same way test_window_close.sh drives the main application.
#
# Scenarios:
#   A. keyboard: Escape on page 0 closes the wizard; Enter advances 0->1, a
#      second Enter without a source never reaches page 2, Escape closes.
#   B. YAML flow (mouse + chooser): Next -> Choose file -> pick a partial
#      export -> summary page -> Import hands over to __importNodes and the
#      wizard exits (the YAML branch never shows the result page).
#   C. PuTTY flow (mouse): format radio -> choose .reg -> summary with the
#      proxy opt-in checkbox -> Back/Next -> Import with proxy=1 -> result
#      page (Close only) -> Close exits.
#   D. chooser cancel: Escape closes the chooser, the wizard stays on page 1
#      without a source.
#   E. mismatch guard: picking a non-export .yml under the YAML format shows
#      the _wMessage error; dismissing it (WM_DELETE) keeps the wizard on
#      page 1 and nothing is imported.
#
# Usage:
#   t/gui/test_import_wizard.sh
#
# Environment:
#   KEEP=1              keep the temporary work directory (logs, fixtures)
#   ASBRU_TEST_DIR=DIR  use DIR for the cfg/, logs/ and src/ subdirectories; only
#                       subdirectories created by this run are removed on exit
#
# Requires: Linux, DISPLAY (X11/Xwayland), xdotool, python3 with libX11
# (scenario E sends WM_DELETE_WINDOW), perl with Gtk3 and YAML.  No D-Bus
# session is needed - the probe never touches the keyring or the tray.
#
# shellcheck policy: shellcheck is not installable in the WSL ALT test
# environment (no root, broken apt cache - verified 2026-12-31), so disable
# directives are added only where the pattern is certainly safe, each with a
# one-line rationale.
set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
PROBE=$ROOT/t/gui/wizard_probe.pl

die() { echo "ERROR: $*" >&2; exit 1; }

command -v perl >/dev/null 2>&1 || die "perl not found"
command -v xdotool >/dev/null 2>&1 || die "xdotool not found"
command -v python3 >/dev/null 2>&1 || die "python3 not found"
[ -n "${DISPLAY:-}" ] || die "DISPLAY is not set (X11 or Xwayland is required)"
perl -MGtk3 -e 1 2>/dev/null || die "Perl module Gtk3 not found"
perl -MYAML -e 1 2>/dev/null || die "Perl module YAML not found"
# Force the X11 backend before the preflight loads the module under test, so
# a Wayland session cannot make the preflight initialise the wrong backend
# (review N2).
export GDK_BACKEND=x11
# Load the module under test with the project include paths: a missing
# transitive dependency (YAML::XS, Net::ARP, ...) would otherwise surface
# as a mysterious "wizard did not start" fifteen seconds later.  The loader's
# own error is shown when the load fails so the real cause stays visible
# (review N2); on success it is discarded - the preflight runs before
# ASBRU_CFG is set, so PACUtils/Glib emit benign load-time warnings that
# would otherwise pollute every green run's log.
if ! PREFLIGHT_ERR=$(perl -I"$ROOT/lib" -I"$ROOT/lib/ex" -I"$ROOT/lib/edit" -e 'require PACImportWizard' 2>&1); then
    [ -n "$PREFLIGHT_ERR" ] && printf '%s\n' "$PREFLIGHT_ERR" >&2
    die "cannot load PACImportWizard (see the loader error above)"
fi
python3 -c 'import ctypes, ctypes.util; ctypes.CDLL(ctypes.util.find_library("X11") or "libX11.so.6")' 2>/dev/null \
    || die "libX11 not found (required for XSendEvent)"
[ -f "$PROBE" ] || die "missing $PROBE"
[ -f "$ROOT/t/lib/fixtures/import/mini_putty.reg" ] || die "missing mini_putty.reg fixture"

OWN_WORK=0
OWN_CFG=0
OWN_LOGS=0
OWN_SRC=0
OWN_HOME=0
if [ -n "${ASBRU_TEST_DIR:-}" ]; then
    WORK=$ASBRU_TEST_DIR
    mkdir -p "$WORK" || die "cannot create $WORK"
else
    WORK=$(mktemp -d "${TMPDIR:-/tmp}/asbrux-wizard.XXXXXX") || die "mktemp failed"
    OWN_WORK=1
fi
CFG=$WORK/cfg
LOGS=$WORK/logs
HOME_DIR=$WORK/home
[ -e "$CFG" ] || OWN_CFG=1
[ -e "$LOGS" ] || OWN_LOGS=1
[ -e "$WORK/src" ] || OWN_SRC=1
[ -e "$HOME_DIR" ] || OWN_HOME=1
mkdir -p "$CFG" "$LOGS" "$WORK/src" "$HOME_DIR" || die "cannot create test directories"

# Hermetic HOME for the probe: the nested file chooser would otherwise open
# in the real $HOME and GTK could add entries to the user's recent-files
# list.  Cookie-auth X setups read ~/.Xauthority, so give the probe a copy;
# WSLg authenticates via XDG_RUNTIME_DIR (no .Xauthority) and needs nothing.
if [ -n "${HOME:-}" ] && [ -f "$HOME/.Xauthority" ]; then
    cp -f "$HOME/.Xauthority" "$HOME_DIR/.Xauthority" 2>/dev/null || true
fi

# Fixed, predictable UI language; isolated config dir (the probe stubs the
# config object anyway, PACUtils still reads ASBRU_CFG at load time).
export ASBRU_CFG="$CFG"
export ASBRU_LANGUAGE=en
unset LANGUAGE ASBRU_UI_LANG
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

# Test sources: a valid partial AsbruX export, a plain (invalid) .yml and a
# copy of the PuTTY .reg fixture.
YAML_FIXTURE=$WORK/src/export_partial.yml
BADYML_FIXTURE=$WORK/src/not_export.yml
PUTTY_FIXTURE=$WORK/src/mini_putty.reg
cat > "$YAML_FIXTURE" <<'YAML'
---
__PAC__EXPORTED__:
  children:
    fixture-conn-0000000000000000000001: 1
    fixture-group-0000000000000000000002: 1
fixture-conn-0000000000000000000001:
  name: Fixture connection
  _is_group: 0
fixture-group-0000000000000000000002:
  name: Fixture group
  _is_group: 1
YAML
cat > "$BADYML_FIXTURE" <<'YAML'
---
hello: world
YAML
cp -f "$ROOT/t/lib/fixtures/import/mini_putty.reg" "$PUTTY_FIXTURE" || die "cannot copy the .reg fixture"

PROBE_PID=
WID=
LOG=
LOGN=0
FAILS=0

is_running() {
    local pid=$1 state
    [ -n "$pid" ] || return 1
    [ -r "/proc/$pid/stat" ] || return 1
    state=$(awk '{print $3}' "/proc/$pid/stat" 2>/dev/null) || return 1
    [ "$state" != Z ]
}

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

wait_gone() {
    local pid=$1 deadline=$((SECONDS + $2))
    while [ "$SECONDS" -lt "$deadline" ]; do
        is_running "$pid" || return 0
        sleep 0.2
    done
    ! is_running "$pid"
}

# --- probe lifecycle ---------------------------------------------------------

launch_probe() {
    LOGN=$((LOGN + 1))
    LOG=$LOGS/probe.$LOGN.out
    # Truncate (not append): a reused ASBRU_TEST_DIR must never inherit the
    # previous run's markers - one stale STATE/STUB line satisfies a wait and
    # can hang the suite (review M1).
    # HOME override is a simple-command prefix: bash forks once and $! stays
    # the perl PID, so the _NET_WM_PID window filter keeps working.
    HOME="$HOME_DIR" perl "$PROBE" >"$LOG" 2>&1 </dev/null &
    PROBE_PID=$!
}

teardown_probe() {
    if [ -n "$PROBE_PID" ]; then
        if is_running "$PROBE_PID"; then
            kill -TERM "$PROBE_PID" 2>/dev/null || true
            wait_gone "$PROBE_PID" 3 || true
            if is_running "$PROBE_PID"; then
                kill -KILL "$PROBE_PID" 2>/dev/null || true
            fi
        fi
        # Reap unconditionally: a probe that already exited on its own would
        # otherwise linger as a zombie until this shell exits (review m5).
        wait "$PROBE_PID" 2>/dev/null || true
        PROBE_PID=
    fi
}

wait_probe_done() {
    # The probe printed WIZARD_DONE; give its GTK teardown a bounded moment,
    # then reap it and return its exit status - a stalled teardown must not
    # hang the whole script (review nit).
    local deadline=$((SECONDS + 10))
    while is_running "$PROBE_PID" && [ "$SECONDS" -lt "$deadline" ]; do
        sleep 0.2
    done
    if is_running "$PROBE_PID"; then
        kill -KILL "$PROBE_PID" 2>/dev/null || true
    fi
    wait "$PROBE_PID" 2>/dev/null
    local rc=$?
    PROBE_PID=
    return "$rc"
}

# --- window helpers ----------------------------------------------------------

# Window search by title, filtered to the probe's own windows via
# _NET_WM_PID (which GTK sets on every toplevel) so a leftover window of an
# earlier probe can never match.  xdotool search cannot be trusted to combine
# --pid with --name (run 2: a chooser query came back with the process's main
# toplevel), so the pid filter runs here over every title-search candidate.
search_win() {
    local pid=$1 name=$2 w
    # shellcheck disable=SC2046  # word splitting is the point: one window id per word
    for w in $(xdotool search --onlyvisible --name "$name" 2>/dev/null); do
        if [ "$(xdotool getwindowpid "$w" 2>/dev/null)" = "$pid" ]; then
            printf '%s' "$w"
            return 0
        fi
    done
    return 1
}

wizard_window() {
    search_win "$PROBE_PID" '^Import connections'
}

wait_wizard_window() {
    local deadline=$((SECONDS + 15)) win
    while [ "$SECONDS" -lt "$deadline" ]; do
        win=$(wizard_window)
        if [ -n "$win" ]; then
            printf '%s' "$win"
            return 0
        fi
        is_running "$PROBE_PID" || return 1
        sleep 0.2
    done
    return 1
}

chooser_window() {
    search_win "$PROBE_PID" '^Choose a file to import'
}

wait_chooser_window() {
    local deadline=$((SECONDS + ${1:-8})) cwin
    while [ "$SECONDS" -lt "$deadline" ]; do
        cwin=$(chooser_window)
        if [ -n "$cwin" ]; then
            printf '%s' "$cwin"
            return 0
        fi
        is_running "$PROBE_PID" || return 1
        sleep 0.2
    done
    return 1
}

wait_chooser_gone() {
    local deadline=$((SECONDS + ${1:-6}))
    while [ "$SECONDS" -lt "$deadline" ]; do
        [ -z "$(chooser_window)" ] && return 0
        is_running "$PROBE_PID" || return 0
        sleep 0.2
    done
    [ -z "$(chooser_window)" ]
}

msg_window() {
    search_win "$PROBE_PID" 'Connection Manager : Message'
}

wait_msg_window() {
    local deadline=$((SECONDS + ${1:-8})) mwin
    while [ "$SECONDS" -lt "$deadline" ]; do
        mwin=$(msg_window)
        if [ -n "$mwin" ]; then
            printf '%s' "$mwin"
            return 0
        fi
        is_running "$PROBE_PID" || return 1
        sleep 0.2
    done
    return 1
}

wait_msg_gone() {
    local deadline=$((SECONDS + ${1:-6}))
    while [ "$SECONDS" -lt "$deadline" ]; do
        [ -z "$(msg_window)" ] && return 0
        is_running "$PROBE_PID" || return 0
        sleep 0.2
    done
    [ -z "$(msg_window)" ]
}

# --- input helpers -----------------------------------------------------------

# Focus a window and verify it actually took.  The WSL display drops X input
# focus after nested dialogs close (reproduced on ef480ff, pre-C12): with
# focus elsewhere, keys go to the wrong window.  windowfocus alone is not
# enough on focus-stealing WMs, so escalate to windowactivate (_NET_ACTIVE_
# WINDOW) and re-check; getwindowfocus returns the toplevel client window
# (no reparenting under WSLg).  A match must stay stable for a beat: WSLg
# reports the X input focus immediately while its input routing can still
# be catching up.  Five tries, then fail loud - a loud failure beats sending
# keys blind.
focus_window() {
    local win=$1 cur tries=0
    while [ "$tries" -lt 5 ]; do
        tries=$((tries + 1))
        xdotool windowfocus --sync "$win" 2>/dev/null || return 1
        sleep 0.05
        cur=$(xdotool getwindowfocus 2>/dev/null)
        if [ "$cur" = "$win" ]; then
            sleep 0.1
            [ "$(xdotool getwindowfocus 2>/dev/null)" = "$win" ] && return 0
        else
            xdotool windowactivate --sync "$win" 2>/dev/null || true
            sleep 0.1
        fi
    done
    return 1
}

send_key() {
    local win=$1 key=$2
    focus_window "$win" || return 1
    # No --clearmodifiers here: on the WSL display the first synthetic key
    # of a clearmodifiers burst is dropped when it follows a fresh
    # windowfocus (diagnostic 2026-12-31: clearmod+Escape dropped at 0s on
    # a newly opened wizard, plain Escape delivered, clearmod+Escape
    # delivered again after a 2s settle).  Nothing in this script ever
    # leaves a modifier held, so the clear is pure defence - and it cost
    # scenario A1 its key.
    xdotool key "$key" 2>/dev/null || return 1
    return 0
}

# Send a key and re-send it when the expected effect does not show up.  The WSL
# display drops the occasional first synthetic keypress even when the X input
# focus is verified stable (diagnostics 2026-12-31: ~1 run in 8 lost the plain
# Escape on a freshly opened wizard while getwindowfocus reported the right
# window the whole time).  Retrying on a missing effect keeps every assertion
# honest - the effect must appear within its deadline - while absorbing the
# transport flake; after 3 tries the scenario fails as loudly as before.
#   $1 window, $2 key, $3 effect-check command, $4.. arguments for the check.
send_key_until() {
    local win=$1 key=$2 check=$3
    shift 3
    local tries=0
    while :; do
        send_key "$win" "$key" || return 1
        if "$check" "$@"; then
            return 0
        fi
        tries=$((tries + 1))
        [ "$tries" -ge 3 ] && return 1
        sleep 0.5
    done
}

# Send WM_DELETE_WINDOW to a window, exactly like a window manager's close
# button (same helper as test_window_close.sh).
send_wm_delete() {
    local win=$1
    python3 - "$win" <<'PY'
import ctypes
import ctypes.util
import sys

win = int(sys.argv[1])
x11 = ctypes.CDLL(ctypes.util.find_library("X11") or "libX11.so.6")

CLIENT_MESSAGE = 33


class ClientMessageData(ctypes.Union):
    _fields_ = [
        ("b", ctypes.c_char * 20),
        ("s", ctypes.c_short * 10),
        ("l", ctypes.c_long * 5),
    ]


class ClientMessageEvent(ctypes.Structure):
    _fields_ = [
        ("type", ctypes.c_int),
        ("serial", ctypes.c_ulong),
        ("send_event", ctypes.c_int),
        ("display", ctypes.c_void_p),
        ("window", ctypes.c_ulong),
        ("message_type", ctypes.c_ulong),
        ("format", ctypes.c_int),
        ("data", ClientMessageData),
    ]


class Event(ctypes.Union):
    _fields_ = [
        ("type", ctypes.c_int),
        ("xclient", ClientMessageEvent),
        ("pad", ctypes.c_long * 24),
    ]


x11.XOpenDisplay.restype = ctypes.c_void_p
x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
x11.XInternAtom.restype = ctypes.c_ulong
x11.XInternAtom.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int]
x11.XSendEvent.restype = ctypes.c_int
x11.XSendEvent.argtypes = [
    ctypes.c_void_p,
    ctypes.c_ulong,
    ctypes.c_int,
    ctypes.c_long,
    ctypes.c_void_p,
]
x11.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]
x11.XFlush.argtypes = [ctypes.c_void_p]
x11.XCloseDisplay.argtypes = [ctypes.c_void_p]

dpy = x11.XOpenDisplay(None)
if not dpy:
    sys.exit("cannot open display")

wm_protocols = x11.XInternAtom(dpy, b"WM_PROTOCOLS", 0)
wm_delete = x11.XInternAtom(dpy, b"WM_DELETE_WINDOW", 0)

ev = Event()
ev.xclient.type = CLIENT_MESSAGE
ev.xclient.serial = 0
ev.xclient.send_event = 1
ev.xclient.display = dpy
ev.xclient.window = win
ev.xclient.message_type = wm_protocols
ev.xclient.format = 32
ev.xclient.data.l[0] = wm_delete
ev.xclient.data.l[1] = 0  # CurrentTime
ev.xclient.data.l[2] = 0

sent = x11.XSendEvent(dpy, win, 0, 0, ctypes.cast(ctypes.byref(ev), ctypes.c_void_p))
x11.XFlush(dpy)
x11.XSync(dpy, 0)
if not sent:
    x11.XCloseDisplay(dpy)
    sys.exit("XSendEvent failed")
x11.XCloseDisplay(dpy)
PY
}

# Type a path into the chooser's location entry (Ctrl+L) and confirm it.
pick_in_chooser() {
    local path=$1 cwin
    cwin=$(wait_chooser_window) || return 1
    # Same focus risk as send_key: ctrl+l/type must reach the chooser (the
    # drop-no-clearmodifiers rule from send_key applies to all key sends).
    focus_window "$cwin" || return 1
    xdotool key ctrl+l 2>/dev/null || return 1
    sleep 0.3
    xdotool type --delay 25 "$path" 2>/dev/null || return 1
    sleep 0.3
    xdotool key Return 2>/dev/null || return 1
    return 0
}

# --- log helpers -------------------------------------------------------------

wait_log() {
    local pat=$1 deadline=$((SECONDS + ${2:-10}))
    while [ "$SECONDS" -lt "$deadline" ]; do
        grep -qE "$pat" "$LOG" 2>/dev/null && return 0
        sleep 0.2
    done
    return 1
}

assert_log_fixed() {
    if grep -qF "$2" "$LOG" 2>/dev/null; then pass "$1"; else fail "$1 (missing: $2)"; fi
}

assert_no_log() {
    if grep -qE "$2" "$LOG" 2>/dev/null; then fail "$1 (unexpected: $2)"; else pass "$1"; fi
}

page_label_has() {
    # $1 = page number, $2 = fixed label text.  The page filter keeps the
    # assertion meaningful when the same text also appears on another page
    # (review m4 - the import warning renders on both summary and result).
    grep -E "^PAGE_LABEL page=$1 " "$LOG" 2>/dev/null | grep -qF "$2"
}

wait_page() {
    # Wait until the wizard's CURRENT page (the last STATE line) equals $1,
    # then let the printer emit the WIDGET/PAGE_LABEL block that belongs to
    # it.  The last-line check keeps the wait meaningful when a scenario
    # revisits a page: a whole-log grep would match the first visit and
    # return at once (review M2 - Back/Next in scenario C).
    local want=$1 deadline=$((SECONDS + ${2:-8}))
    while [ "$SECONDS" -lt "$deadline" ]; do
        [ "$(current_page)" = "$want" ] && break
        sleep 0.2
    done
    [ "$(current_page)" = "$want" ] || return 1
    sleep 0.3
    return 0
}

current_page() {
    grep -E '^STATE ' "$LOG" 2>/dev/null | tail -n 1 | sed -n 's/.*page=\([0-9]*\).*/\1/p'
}

widget_vis() {
    local key=$1 line
    line=$(grep -E "^WIDGET $key " "$LOG" 2>/dev/null | tail -n 1)
    [ -n "$line" ] || { printf '?'; return 0; }
    printf '%s\n' "$line" | sed -n 's/.* vis=\([01]\)$/\1/p'
}

# Click the centre of a widget whose latest printed geometry is visible and
# non-zero.  The printer re-emits the widget block as geometries settle, so
# retry briefly; a hidden or not-yet-allocated widget is not clickable yet.
click_widget() {
    local key=$1 line x y w h cx cy tries=0
    while :; do
        line=$(grep -E "^WIDGET $key " "$LOG" 2>/dev/null | tail -n 1)
        if [ -n "$line" ]; then
            x=$(printf '%s\n' "$line" | sed -n 's/.* x=\([0-9][0-9]*\) .*/\1/p')
            y=$(printf '%s\n' "$line" | sed -n 's/.* y=\([0-9][0-9]*\) .*/\1/p')
            w=$(printf '%s\n' "$line" | sed -n 's/.* w=\([0-9][0-9]*\) .*/\1/p')
            h=$(printf '%s\n' "$line" | sed -n 's/.* h=\([0-9][0-9]*\) .*/\1/p')
            if [ -n "$x" ] && [ -n "$y" ] && [ -n "$w" ] && [ -n "$h" ] \
               && [ "$w" -gt 0 ] && [ "$h" -gt 0 ] \
               && printf '%s' "$line" | grep -q ' vis=1$'; then
                break
            fi
        fi
        tries=$((tries + 1))
        if [ "$tries" -ge 25 ]; then
            echo "click_widget: no visible allocated geometry for '$key' in the log" >&2
            return 1
        fi
        sleep 0.2
    done
    cx=$((x + w / 2))
    cy=$((y + h / 2))
    [ -n "$WID" ] || return 1
    xdotool mousemove --window "$WID" "$cx" "$cy" click 1 2>/dev/null
}

# Click the format radio whose label contains $1.  The probe keys radios
# positionally (radio0..N in tree order); matching on the product name in
# the label keeps the scenario alive when the list grows or is reordered.
# The driver forces ASBRU_LANGUAGE=en, so labels are the stable English ones.
click_radio_by_label() {
    local want=$1 found= line rest key label
    while IFS= read -r line; do
        rest=${line#WIDGET }
        key=${rest%% *}
        rest=${rest#"$key" }
        label=${rest%% x=*}
        case $label in
            *"$want"*) found=$key ;;
        esac
    done < <(grep -E '^WIDGET radio[0-9]+ ' "$LOG" 2>/dev/null)
    if [ -z "$found" ]; then
        echo "click_radio_by_label: no format radio with '$want' in its label" >&2
        return 1
    fi
    click_widget "$found"
}

dump_logs() {
    local f
    for f in "$LOGS"/probe.*.out; do
        [ -f "$f" ] || continue
        echo "--- $f (tail) ---"
        tail -n 25 "$f" 2>/dev/null || true
    done
    echo "Work directory: $WORK (use KEEP=1 to retain it)"
}

cleanup() {
    teardown_probe
    if [ "${KEEP:-0}" = 1 ]; then
        echo "Work directory kept: $WORK"
    elif [ "$OWN_WORK" = 1 ]; then
        rm -rf "$WORK"
    else
        # ASBRU_TEST_DIR belongs to the caller: remove only subdirectories
        # this run created, never the directory itself.
        [ "$OWN_CFG" = 1 ] && rm -rf "$CFG"
        [ "$OWN_LOGS" = 1 ] && rm -rf "$LOGS"
        [ "$OWN_SRC" = 1 ] && rm -rf "$WORK/src"
        [ "$OWN_HOME" = 1 ] && rm -rf "$HOME_DIR"
    fi
}
trap cleanup EXIT

# Start a probe, wait for the wizard window and the first page-0 state; sets
# the global WID on success.  Never call this inside $(...): launch_probe
# assigns PROBE_PID/LOG and the probe must stay a child of THIS shell (run 1
# lesson: a command-substitution subshell orphaned the probe and lost its
# pid/log, so every wait/grep helper saw empty values).
start_wizard() {
    WID=
    launch_probe
    WID=$(wait_wizard_window)
    [ -n "$WID" ] || return 1
    wait_page 0 10 || return 1
    return 0
}

# --- scenarios ---------------------------------------------------------------

run_scenario_a() {
    echo "== Scenario A: keyboard navigation =="
    local rc cwin

    # A1: Escape on page 0 closes the wizard without any import call.
    if ! start_wizard; then
        fail "A1: wizard did not start"
        dump_logs
        teardown_probe
        return
    fi
    if ! send_key_until "$WID" Escape wait_log '^WIZARD_DONE' 8; then
        fail "A1: wizard did not finish after Escape"
        dump_logs
        teardown_probe
        return
    fi
    wait_probe_done
    rc=$?
    if [ "$rc" -eq 0 ]; then
        pass "A1: Escape on page 0 exits the wizard cleanly"
    else
        fail "A1: probe exit status $rc after Escape"
        dump_logs
        teardown_probe
    fi
    assert_no_log "A1: cancelling imports nothing" 'STUB_'

    # A2: Enter advances 0->1; a second Enter without a source must never
    # reach page 2.  If focus happens to sit on Choose, the chooser may open
    # (harmless per the wizard's design) - close it again and continue.
    if ! start_wizard; then
        fail "A2: wizard did not start"
        dump_logs
        teardown_probe
        return
    fi
    if ! send_key_until "$WID" Return wait_page 1; then
        fail "A2: Enter did not advance to page 1"
        dump_logs
        teardown_probe
        return
    fi
    pass "A2: Enter advances from page 0 to page 1"
    send_key "$WID" Return || true
    # Poll for the chooser instead of one late check: one that opens slower
    # than a fixed sleep would be missed, and the final Escape would then go
    # to the wizard while the chooser still holds the keyboard grab
    # (review m1).
    if cwin=$(wait_chooser_window 3); then
        send_key "$cwin" Escape || true
        wait_chooser_gone 5 || true
    fi
    if [ "$(current_page)" = 1 ]; then
        pass "A2: Enter without a source stays on page 1"
    else
        fail "A2: page state after the second Enter is not page 1"
    fi
    assert_no_log "A2: no summary page without a source" '^STATE page=2 '
    if send_key_until "$WID" Escape wait_log '^WIZARD_DONE' 8 && wait_probe_done; then
        pass "A2: Escape closes the wizard after the failed advance"
    else
        fail "A2: wizard did not finish on the final Escape"
        dump_logs
    fi
    assert_no_log "A2: keyboard-only run imports nothing" 'STUB_'
    teardown_probe
}

run_scenario_b() {
    echo "== Scenario B: YAML flow (mouse + chooser) =="
    local rc

    if ! start_wizard; then
        fail "B: wizard did not start"
        dump_logs
        teardown_probe
        return
    fi

    # Page 0 shows only Cancel and Next.
    [ "$(widget_vis back)" = 0 ] && pass "B: Back hidden on page 0" || fail "B: Back visible on page 0"
    [ "$(widget_vis import)" = 0 ] && pass "B: Import hidden on page 0" || fail "B: Import visible on page 0"
    [ "$(widget_vis close)" = 0 ] && pass "B: Close hidden on page 0" || fail "B: Close visible on page 0"

    if ! click_widget next || ! wait_page 1; then
        fail "B: Next click did not reach page 1"
        dump_logs
        teardown_probe
        return
    fi
    pass "B: Next click advances to page 1"

    if ! click_widget choose; then
        fail "B: cannot click Choose file"
        dump_logs
        teardown_probe
        return
    fi
    if ! pick_in_chooser "$YAML_FIXTURE" || ! wait_chooser_gone; then
        fail "B: cannot pick the YAML fixture in the chooser"
        dump_logs
        teardown_probe
        return
    fi
    if wait_log ' ready=1' 8 && grep -qF "path=$YAML_FIXTURE ready=1" "$LOG"; then
        pass "B: picked source is validated and shown"
    else
        fail "B: picked source was not accepted"
    fi

    # Enter from page 1 (focus sits on Next after the pick) -> summary.
    if ! send_key_until "$WID" Return wait_page 2; then
        fail "B: Enter did not reach the summary page"
        dump_logs
        teardown_probe
        return
    fi
    pass "B: Enter advances to the summary page"
    if page_label_has 2 'Partial export' && page_label_has 2 '2 element(s)'; then
        pass "B: summary shows the partial-export element count"
    else
        fail "B: summary does not show the partial-export element count"
    fi

    # Enter from page 2 (focus sits on Import) -> YAML hand-over: the wizard
    # destroys itself and PACMain::__importNodes runs afterwards.
    if ! send_key_until "$WID" Return wait_log '^STUB_IMPORT_NODES' 8; then
        fail "B: Import did not hand over to __importNodes"
        dump_logs
        teardown_probe
        return
    fi
    pass "B: YAML import handed over to __importNodes"
    assert_log_fixed "B: hand-over carries path and parent uuid" \
        "STUB_IMPORT_NODES path=[$YAML_FIXTURE] uuid=[WIZARD_TEST_UUID]"
    if wait_log '^WIZARD_DONE' 8 && wait_probe_done; then
        pass "B: wizard exits after the YAML hand-over"
    else
        fail "B: wizard did not exit after the hand-over"
        dump_logs
    fi
    assert_no_log "B: external import stubs never called" 'STUB_DO_IMPORT|STUB_PARSE'
    teardown_probe
}

run_scenario_c() {
    echo "== Scenario C: PuTTY flow (mouse, checkbox, Back, result) =="
    if ! start_wizard; then
        fail "C: wizard did not start"
        dump_logs
        teardown_probe
        return
    fi

    if ! click_radio_by_label 'PuTTY'; then
        fail "C: no format radio with 'PuTTY' in its label (format list changed?)"
        dump_logs
        teardown_probe
        return
    fi
    if ! wait_log 'format=putty_reg' 5; then
        fail "C: PuTTY radio did not switch the format"
        dump_logs
        teardown_probe
        return
    fi
    pass "C: PuTTY radio selects the format"

    if ! click_widget next || ! wait_page 1; then
        fail "C: Next did not reach page 1"
        dump_logs
        teardown_probe
        return
    fi
    if ! click_widget choose || ! pick_in_chooser "$PUTTY_FIXTURE" || ! wait_chooser_gone; then
        fail "C: cannot pick the .reg fixture in the chooser"
        dump_logs
        teardown_probe
        return
    fi
    if ! wait_log ' ready=1' 8 || ! send_key_until "$WID" Return wait_page 2; then
        fail "C: summary page not reached"
        dump_logs
        teardown_probe
        return
    fi
    pass "C: .reg source accepted and summary page reached"
    assert_log_fixed "C: preview parsed without proxy passwords" \
        "STUB_PARSE path=[$PUTTY_FIXTURE] fmt=[putty_reg] secrets=[0]"
    if page_label_has 2 'Sessions to import: 2'; then
        pass "C: summary shows the parsed session count"
    else
        fail "C: summary does not show the parsed session count"
    fi
    [ "$(widget_vis proxy)" = 1 ] && pass "C: proxy opt-in checkbox shown" || fail "C: proxy checkbox missing"

    # Back returns to page 1, Next rebuilds the summary (checkbox resets).
    if ! click_widget back || ! wait_page 1; then
        fail "C: Back did not return to page 1"
        dump_logs
        teardown_probe
        return
    fi
    pass "C: Back returns to page 1"
    if ! click_widget next || ! wait_page 2; then
        fail "C: Next did not rebuild the summary page"
        dump_logs
        teardown_probe
        return
    fi
    # The rebuild must have re-parsed the source, and no parse (first or
    # re-) may have read proxy passwords - asserted here so the second parse
    # of the Back/Next cycle is covered too (review N1).
    if [ "$(grep -c '^STUB_PARSE ' "$LOG")" -ge 2 ]; then
        pass "C: summary rebuild re-parsed the source"
    else
        fail "C: summary rebuild did not re-parse the source"
    fi
    assert_no_log "C: no preview parse reads proxy passwords" 'STUB_PARSE .*secrets=\[1\]'

    # Opt in to the proxy passwords, then import.
    if ! click_widget proxy || ! click_widget import || ! wait_log '^STUB_DO_IMPORT' 8; then
        fail "C: Import did not run _doImport"
        dump_logs
        teardown_probe
        return
    fi
    assert_log_fixed "C: import runs with the proxy opt-in and parent uuid" \
        "STUB_DO_IMPORT path=[$PUTTY_FIXTURE] fmt=[putty_reg] proxy=[1] uuid=[WIZARD_TEST_UUID]"
    if wait_page 3; then
        pass "C: result page shown after the import"
    else
        fail "C: result page not shown"
        dump_logs
        teardown_probe
        return
    fi
    if page_label_has 3 'Import finished' \
        && page_label_has 3 '2 session(s) added to group Imported fixtures' \
        && page_label_has 3 'cannot read fixture.reg: permission denied' \
        && page_label_has 3 '1 password(s) were NOT imported.'; then
        pass "C: result page renders counts, warning and secrets notice"
    else
        fail "C: result page content incomplete"
    fi
    [ "$(widget_vis cancel)" = 0 ] && pass "C: Cancel hidden on the result page" || fail "C: Cancel visible on the result page"
    [ "$(widget_vis close)" = 1 ] && pass "C: Close shown on the result page" || fail "C: Close missing on the result page"

    if ! click_widget close || ! wait_log '^WIZARD_DONE' 8 || ! wait_probe_done; then
        fail "C: Close did not exit the wizard"
        dump_logs
        teardown_probe
        return
    fi
    pass "C: Close exits the wizard cleanly"
    assert_no_log "C: YAML hand-over not used for external formats" 'STUB_IMPORT_NODES'
    teardown_probe
}

run_scenario_d() {
    echo "== Scenario D: chooser cancel =="
    local cwin

    if ! start_wizard; then
        fail "D: wizard did not start"
        dump_logs
        teardown_probe
        return
    fi
    if ! click_widget next || ! wait_page 1; then
        fail "D: Next did not reach page 1"
        dump_logs
        teardown_probe
        return
    fi
    if ! click_widget choose; then
        fail "D: cannot click Choose file"
        dump_logs
        teardown_probe
        return
    fi
    cwin=$(wait_chooser_window)
    if [ -z "$cwin" ]; then
        fail "D: chooser did not open"
        dump_logs
        teardown_probe
        return
    fi
    pass "D: chooser opens from page 1"
    if ! send_key_until "$cwin" Escape wait_chooser_gone; then
        fail "D: Escape did not close the chooser"
        dump_logs
        teardown_probe
        return
    fi
    pass "D: Escape closes the chooser"
    if [ "$(current_page)" = 1 ]; then
        pass "D: wizard stays on page 1"
    else
        fail "D: wizard left page 1 after the chooser cancel"
    fi
    assert_no_log "D: no source selected after cancel" ' ready=1'
    if send_key_until "$WID" Escape wait_log '^WIZARD_DONE' 8 && wait_probe_done; then
        pass "D: wizard exits on Escape"
    else
        fail "D: wizard did not exit on Escape"
        dump_logs
    fi
    assert_no_log "D: chooser cancel imports nothing" 'STUB_'
    teardown_probe
}

run_scenario_e() {
    echo "== Scenario E: invalid YAML shows the error message =="
    local mwin

    if ! start_wizard; then
        fail "E: wizard did not start"
        dump_logs
        teardown_probe
        return
    fi
    if ! click_widget next || ! wait_page 1; then
        fail "E: Next did not reach page 1"
        dump_logs
        teardown_probe
        return
    fi
    if ! click_widget choose || ! pick_in_chooser "$BADYML_FIXTURE" || ! wait_chooser_gone; then
        fail "E: cannot pick the non-export .yml in the chooser"
        dump_logs
        teardown_probe
        return
    fi
    mwin=$(wait_msg_window 8)
    if [ -z "$mwin" ]; then
        fail "E: error message dialog did not appear"
        dump_logs
        teardown_probe
        return
    fi
    pass "E: mismatch shows the _wMessage error dialog"
    if ! send_wm_delete "$mwin" || ! wait_msg_gone; then
        fail "E: message dialog could not be dismissed"
        dump_logs
        teardown_probe
        return
    fi
    pass "E: message dismissed via WM_DELETE"
    if [ "$(current_page)" = 1 ]; then
        pass "E: wizard stays on page 1 after the error"
    else
        fail "E: wizard left page 1 after the error"
    fi
    assert_no_log "E: invalid source not accepted" ' ready=1'
    if send_key_until "$WID" Escape wait_log '^WIZARD_DONE' 8 && wait_probe_done; then
        pass "E: wizard exits on Escape"
    else
        fail "E: wizard did not exit on Escape"
        dump_logs
    fi
    assert_no_log "E: error path imports nothing" 'STUB_'
    teardown_probe
}

final_log_checks() {
    local all
    all=$(cat "$LOGS"/probe.*.out 2>/dev/null)
    if printf '%s' "$all" | grep -q 'PROBE_ERROR'; then
        fail "probe never died with PROBE_ERROR"
    else
        pass "no probe died with PROBE_ERROR"
    fi
    if printf '%s' "$all" | grep -q 'Gtk-CRITICAL'; then
        fail "no Gtk-CRITICAL in any probe log"
        printf '%s\n' "$all" | grep 'Gtk-CRITICAL' | sort -u | head -n 5
    else
        pass "no Gtk-CRITICAL in any probe log"
    fi
    # Surface other GTK/runtime warnings for visibility (not fatal).
    printf '%s\n' "$all" | grep -E 'Gtk-WARNING|WARN:' | sort -u | head -n 10 || true
    # Surface perl warnings the same way - they used to scroll by unnoticed.
    # Whitelist: the PACUtils.pm:833 CFG_DIR load-time warning is pre-existing
    # noise (the t/lib suite prints it too; R_CFG_FILE/CFG_DIR are PACMain
    # globals used by PACUtils at load).
    printf '%s\n' "$all" \
        | grep -E 'used only once|Use of uninitialized|Can.t locate|Odd number|Wide character|Malformed|Deep recursion|isn.t numeric|Ambiguous' \
        | grep -vF 'PACUtils.pm line 833' \
        | sort -u | head -n 10 || true
}

echo "Repository: $ROOT"
echo "Work dir:    $WORK"

run_scenario_a
run_scenario_b
run_scenario_c
run_scenario_d
run_scenario_e
final_log_checks

if [ "$FAILS" -gt 0 ]; then
    echo "Import wizard tests: $FAILS failure(s)"
    exit 1
fi
echo "Import wizard tests: all scenarios passed"
exit 0
