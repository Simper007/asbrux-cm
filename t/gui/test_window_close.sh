#!/usr/bin/env bash
#
# Regression test for closing the main window via the title-bar close button
# (GTK delete_event) and for the "Close to tray" / "Confirm exit" settings.
#
# Scenarios (real GUI, isolated config copy and private D-Bus session):
#   A. close to tray=0, confirm exit=0 -> the process exits cleanly.
#   B. close to tray=0, confirm exit=1 -> Escape keeps the window and process
#      alive; closing again and confirming exits cleanly.
#   C. close to tray=1 -> the window is hidden, the process stays alive, and
#      SIGTERM still terminates it.
#   D. SIGTERM while the confirmation dialog is open -> shutdown cleanup runs
#      and the process exits cleanly.
#
# Usage:
#   t/gui/test_window_close.sh
#
# Environment:
#   KEEP=1              keep the temporary work directory (logs, config copy)
#   ASBRU_TEST_DIR=DIR  use DIR for the cfg/ and logs/ subdirectories; only
#                       subdirectories created by this run are removed on exit
#
# Requires: Linux, DISPLAY (X11/Xwayland), xdotool, dbus-launch, perl with
# YAML::XS, and a Perl Gtk3 installation able to start asbrux-cm.
set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

die() { echo "ERROR: $*" >&2; exit 1; }

command -v perl >/dev/null 2>&1 || die "perl not found"
command -v xdotool >/dev/null 2>&1 || die "xdotool not found"
command -v python3 >/dev/null 2>&1 || die "python3 not found"
command -v dbus-launch >/dev/null 2>&1 || die "dbus-launch not found (install dbus-x11)"
[ -n "${DISPLAY:-}" ] || die "DISPLAY is not set (X11 or Xwayland is required)"
perl -MYAML::XS -e 1 2>/dev/null || die "Perl module YAML::XS not found"
perl -MGtk3 -e 1 2>/dev/null || die "Perl module Gtk3 not found"
python3 -c 'import ctypes, ctypes.util; ctypes.CDLL(ctypes.util.find_library("X11") or "libX11.so.6")' 2>/dev/null \
    || die "libX11 not found (required for XSendEvent)"
[ -f "$ROOT/res/asbru.yml" ] || die "missing $ROOT/res/asbru.yml"
[ -f "$ROOT/asbrux-cm" ] || die "missing $ROOT/asbrux-cm"

OWN_WORK=0
OWN_CFG=0
OWN_LOGS=0
if [ -n "${ASBRU_TEST_DIR:-}" ]; then
    WORK=$ASBRU_TEST_DIR
    mkdir -p "$WORK" || die "cannot create $WORK"
else
    WORK=$(mktemp -d "${TMPDIR:-/tmp}/asbrux-close.XXXXXX") || die "mktemp failed"
    OWN_WORK=1
fi
CFG=$WORK/cfg
LOGS=$WORK/logs
OUT=$LOGS/app.out
ERR=$LOGS/app.err
[ -e "$CFG" ] || OWN_CFG=1
[ -e "$LOGS" ] || OWN_LOGS=1
mkdir -p "$CFG" "$LOGS" || die "cannot create test directories"

# Fixed, predictable UI language and deterministic tray backend.
export GDK_BACKEND=x11
export ASBRU_DESKTOP=other
export ASBRU_DISABLE_COSMIC=1
export ASBRU_DEBUG=1
export ASBRU_CFG="$CFG"
export ASBRU_LANGUAGE=en
unset LANGUAGE ASBRU_UI_LANG
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

APP_PID=
BUS_PID=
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

main_window() {
    xdotool search --onlyvisible --pid "$1" --name '^AsbruX Connection Manager$' 2>/dev/null | head -n 1
}

find_dialog() {
    local pid=$1 main=$2 id dlg= name
    # Prefer the confirmation dialog by title, but never return the main
    # window itself; fall back to any other visible window of the process.
    for id in $(xdotool search --onlyvisible --pid "$pid" 2>/dev/null); do
        [ "$id" = "$main" ] && continue
        name=$(xdotool getwindowname "$id" 2>/dev/null || true)
        case "$name" in
            "Confirm action"*) printf '%s' "$id"; return 0 ;;
        esac
        [ -z "$dlg" ] && dlg=$id
    done
    printf '%s' "$dlg"
}

wait_main_window() {
    local pid=$1 deadline=$((SECONDS + 25)) win
    while [ "$SECONDS" -lt "$deadline" ]; do
        win=$(main_window "$pid")
        if [ -n "$win" ]; then
            printf '%s' "$win"
            return 0
        fi
        is_running "$pid" || return 1
        sleep 0.25
    done
    return 1
}

wait_main_hidden() {
    local pid=$1 deadline=$((SECONDS + 6))
    while [ "$SECONDS" -lt "$deadline" ]; do
        [ -z "$(main_window "$pid")" ] && return 0
        sleep 0.2
    done
    [ -z "$(main_window "$pid")" ]
}

wait_dialog() {
    local pid=$1 main=$2 deadline=$((SECONDS + 6)) dlg
    while [ "$SECONDS" -lt "$deadline" ]; do
        dlg=$(find_dialog "$pid" "$main")
        if [ -n "$dlg" ]; then
            printf '%s' "$dlg"
            return 0
        fi
        is_running "$pid" || return 1
        sleep 0.2
    done
    return 1
}

wait_dialog_gone() {
    local pid=$1 main=$2 deadline=$((SECONDS + 6))
    while [ "$SECONDS" -lt "$deadline" ]; do
        [ -z "$(find_dialog "$pid" "$main")" ] && return 0
        sleep 0.2
    done
    [ -z "$(find_dialog "$pid" "$main")" ]
}

wait_gone() {
    local pid=$1 deadline=$((SECONDS + $2))
    while [ "$SECONDS" -lt "$deadline" ]; do
        is_running "$pid" || return 0
        sleep 0.2
    done
    ! is_running "$pid"
}

# Wait until the 2-second startup guard in _quitProgram() has expired.
# Measured from the moment the main window is already visible, because the
# guard uses PACMain's module load time, not the wrapper launch time.
wait_quit_ready() {
    local deadline=$((SECONDS + 3))
    while [ "$SECONDS" -lt "$deadline" ]; do
        sleep 0.25
    done
}

# Send WM_DELETE_WINDOW to a window, exactly like a window manager's close
# button. xdotool's windowclose destroys the X window directly instead of
# asking the client to close, which crashes GTK apps without a WM running.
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

send_key() {
    local win=$1 key=$2
    xdotool windowfocus --sync "$win" 2>/dev/null || return 1
    sleep 0.3
    xdotool key --clearmodifiers "$key" 2>/dev/null || return 1
    return 0
}

dump_logs() {
    echo "--- $OUT (tail) ---"
    tail -n 30 "$OUT" 2>/dev/null || true
    echo "--- $ERR (tail) ---"
    tail -n 30 "$ERR" 2>/dev/null || true
    echo "Work directory: $WORK (use KEEP=1 to retain it)"
}

cleanup() {
    if is_running "$APP_PID"; then
        kill -TERM "$APP_PID" 2>/dev/null || true
        wait_gone "$APP_PID" 3 || true
        if is_running "$APP_PID"; then
            kill -KILL "$APP_PID" 2>/dev/null || true
        fi
    fi
    APP_PID=
    if [ -n "$BUS_PID" ]; then
        kill "$BUS_PID" 2>/dev/null || true
        BUS_PID=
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
    fi
}
trap cleanup EXIT

# Write a fresh configuration from res/asbru.yml with the settings under test.
# $1 = close to tray, $2 = confirm exit
set_cfg() {
    local tray=$1 confirm=$2
    cp -f "$ROOT/res/asbru.yml" "$CFG/asbru.yml" || return 1
    perl -MYAML::XS -e '
        my ($file) = shift @ARGV;
        my %set = @ARGV;
        my $cfg = YAML::XS::LoadFile($file);
        die "config root is not a hash\n" unless ref($cfg) eq "HASH";
        $cfg->{defaults}{$_} = $set{$_} for keys %set;
        YAML::XS::DumpFile($file, $cfg);
    ' "$CFG/asbru.yml" \
        "close to tray" "$tray" \
        "confirm exit" "$confirm" \
        "save on exit" 1 \
        "auto save" 1 \
        "start iconified" 0 \
        "start maximized" 0 \
        "layout" Traditional || return 1
    rm -f "$CFG/asbru.yml.gui" "$CFG/asbru.yml.tree" \
          "$CFG/asbru.dumper" "$CFG/asbru.nfreeze" "$CFG/asbru.freeze"
    rm -rf "$CFG/tmp" "$CFG/sockets"
}

launch_app() {
    : > "$OUT"
    : > "$ERR"
    unset DBUS_SESSION_BUS_ADDRESS DBUS_SESSION_BUS_PID
    eval "$(dbus-launch --sh-syntax)" || return 1
    BUS_PID=$DBUS_SESSION_BUS_PID
    (
        cd "$ROOT" || exit 1
        exec perl "$ROOT/asbrux-cm" --no-splash
    ) >"$OUT" 2>"$ERR" </dev/null &
    APP_PID=$!
}

stop_bus() {
    if [ -n "$BUS_PID" ]; then
        kill "$BUS_PID" 2>/dev/null || true
        BUS_PID=
    fi
    unset DBUS_SESSION_BUS_ADDRESS DBUS_SESSION_BUS_PID
}

run_scenario_a() {
    local main rc
    echo "== Scenario A: close to tray=0, confirm exit=0 =="
    set_cfg 0 0 || { fail "A: cannot write config"; return; }
    launch_app || { fail "A: cannot start dbus/app"; return; }
    main=$(wait_main_window "$APP_PID")
    if [ -z "$main" ]; then
        fail "A: main window did not appear"
        dump_logs
        return
    fi
    wait_quit_ready
    if ! send_wm_delete "$main"; then
        fail "A: could not send WM_DELETE_WINDOW"
        dump_logs
        return
    fi
    if wait_gone "$APP_PID" 10; then
        wait "$APP_PID"
        rc=$?
        APP_PID=
        stop_bus
        if [ "$rc" -eq 0 ]; then
            pass "A: process exited with status 0"
        else
            fail "A: process exited with status $rc"
        fi
        if grep -q "INFO: Finishing" "$OUT"; then
            pass "A: clean shutdown reached INFO: Finishing"
        else
            fail "A: shutdown did not reach INFO: Finishing"
            dump_logs
        fi
    else
        fail "A: process still running after closing the main window"
        dump_logs
    fi
}

run_scenario_b() {
    local main dlg rc
    echo "== Scenario B: close to tray=0, confirm exit=1 =="
    set_cfg 0 1 || { fail "B: cannot write config"; return; }
    launch_app || { fail "B: cannot start dbus/app"; return; }
    main=$(wait_main_window "$APP_PID")
    if [ -z "$main" ]; then
        fail "B: main window did not appear"
        dump_logs
        return
    fi
    wait_quit_ready

    # First close: confirmation dialog, cancel with Escape.
    if ! send_wm_delete "$main"; then
        fail "B: could not send WM_DELETE_WINDOW"
        dump_logs
        return
    fi
    dlg=$(wait_dialog "$APP_PID" "$main")
    if [ -n "$dlg" ]; then
        pass "B: confirmation dialog appeared on close"
    else
        fail "B: confirmation dialog did not appear"
        dump_logs
        return
    fi
    if is_running "$APP_PID"; then
        pass "B: process stays alive while confirmation is open"
    else
        fail "B: process exited without waiting for confirmation"
        return
    fi

    # A second close request while the dialog is open must be ignored by
    # the quit latch instead of opening another dialog or quitting.
    if ! send_wm_delete "$main"; then
        fail "B: could not send WM_DELETE_WINDOW while dialog is open"
        dump_logs
        return
    fi
    sleep 0.5
    local other_count=0 id
    for id in $(xdotool search --onlyvisible --pid "$APP_PID" 2>/dev/null); do
        [ "$id" = "$main" ] && continue
        other_count=$((other_count + 1))
    done
    if is_running "$APP_PID" && [ "$other_count" -eq 1 ]; then
        pass "B: repeated close while confirmation is open is ignored"
    else
        fail "B: repeated close stacked dialogs or exited (extra windows=$other_count)"
        dump_logs
        return
    fi

    if ! send_key "$dlg" Escape; then
        fail "B: could not send Escape to confirmation dialog"
        dump_logs
        return
    fi
    if wait_dialog_gone "$APP_PID" "$main"; then
        pass "B: Escape dismissed the confirmation dialog"
    else
        fail "B: Escape did not dismiss the confirmation dialog"
        dump_logs
        return
    fi
    sleep 0.3
    if is_running "$APP_PID" && [ -n "$(main_window "$APP_PID")" ]; then
        pass "B: window and process remain after cancelling quit"
    else
        fail "B: closing was not cancelled (process or window gone)"
        dump_logs
        return
    fi

    # Second close: confirm with the default Yes (Return).
    if ! send_wm_delete "$main"; then
        fail "B: could not send WM_DELETE_WINDOW on second close"
        dump_logs
        return
    fi
    dlg=$(wait_dialog "$APP_PID" "$main")
    if [ -z "$dlg" ]; then
        fail "B: confirmation dialog did not reappear on second close"
        dump_logs
        return
    fi
    pass "B: confirmation dialog appeared again on second close"
    if ! send_key "$dlg" Return; then
        fail "B: could not send Return to confirmation dialog"
        dump_logs
        return
    fi
    if wait_gone "$APP_PID" 10; then
        wait "$APP_PID"
        rc=$?
        APP_PID=
        stop_bus
        if [ "$rc" -eq 0 ]; then
            pass "B: process exited with status 0 after confirming quit"
        else
            fail "B: process exited with status $rc after confirming quit"
        fi
    else
        fail "B: process still running after confirming quit"
        dump_logs
    fi
}

run_scenario_c() {
    local main rc
    echo "== Scenario C: close to tray=1 =="
    set_cfg 1 1 || { fail "C: cannot write config"; return; }
    launch_app || { fail "C: cannot start dbus/app"; return; }
    main=$(wait_main_window "$APP_PID")
    if [ -z "$main" ]; then
        fail "C: main window did not appear"
        dump_logs
        return
    fi
    wait_quit_ready
    if ! send_wm_delete "$main"; then
        fail "C: could not send WM_DELETE_WINDOW"
        dump_logs
        return
    fi
    if wait_main_hidden "$APP_PID"; then
        pass "C: main window hidden on close"
    else
        fail "C: main window still visible with close to tray=1"
        dump_logs
        return
    fi
    sleep 0.5
    if is_running "$APP_PID"; then
        pass "C: process stays alive in tray after close"
    else
        fail "C: process exited even though close to tray=1"
        dump_logs
        return
    fi
    kill -TERM "$APP_PID" 2>/dev/null || true
    if wait_gone "$APP_PID" 10; then
        wait "$APP_PID"
        rc=$?
        APP_PID=
        stop_bus
        if [ "$rc" -eq 0 ]; then
            pass "C: SIGTERM exited the process with status 0"
        else
            fail "C: SIGTERM exit status was $rc"
        fi
    else
        fail "C: process did not exit on SIGTERM"
        dump_logs
    fi
}

run_scenario_d() {
    local main dlg rc
    echo "== Scenario D: SIGTERM while confirmation dialog is open =="
    set_cfg 0 1 || { fail "D: cannot write config"; return; }
    launch_app || { fail "D: cannot start dbus/app"; return; }
    main=$(wait_main_window "$APP_PID")
    if [ -z "$main" ]; then
        fail "D: main window did not appear"
        dump_logs
        return
    fi
    wait_quit_ready
    if ! send_wm_delete "$main"; then
        fail "D: could not send WM_DELETE_WINDOW"
        dump_logs
        return
    fi
    dlg=$(wait_dialog "$APP_PID" "$main")
    if [ -z "$dlg" ]; then
        fail "D: confirmation dialog did not appear"
        dump_logs
        return
    fi
    # A forced signal exit must not be suppressed by the quit latch while
    # the confirmation prompt is open: it has to run the shutdown cleanup.
    kill -TERM "$APP_PID" 2>/dev/null || true
    if wait_gone "$APP_PID" 10; then
        wait "$APP_PID"
        rc=$?
        APP_PID=
        stop_bus
        if [ "$rc" -eq 0 ]; then
            pass "D: SIGTERM during confirmation exits with status 0"
        else
            fail "D: SIGTERM during confirmation exited with status $rc"
        fi
        if grep -q "INFO: Finishing" "$OUT"; then
            pass "D: signal exit still ran the shutdown cleanup"
        else
            fail "D: signal exit skipped the shutdown cleanup"
            dump_logs
        fi
    else
        fail "D: process still running after SIGTERM during confirmation"
        dump_logs
    fi
}

teardown_app() {
    if is_running "$APP_PID"; then
        kill -TERM "$APP_PID" 2>/dev/null || true
        wait_gone "$APP_PID" 3 || kill -KILL "$APP_PID" 2>/dev/null || true
        wait "$APP_PID" 2>/dev/null || true
    fi
    APP_PID=
    stop_bus
}

echo "Repository: $ROOT"
echo "Work dir:    $WORK"

run_scenario_a
teardown_app

run_scenario_b
teardown_app

run_scenario_c
teardown_app

run_scenario_d
teardown_app

if [ "$FAILS" -gt 0 ]; then
    echo "Window close tests: $FAILS failure(s)"
    exit 1
fi
echo "Window close tests: all scenarios passed"
exit 0
