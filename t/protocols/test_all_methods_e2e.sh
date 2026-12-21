#!/usr/bin/env bash
#
# End-to-end regression test for AsbruX connection methods.
#
# For every method it starts the real GUI once with stub client binaries first
# in PATH and checks that:
#   * the expected client is launched (and shows its argument list);
#   * RDP embedding hands the *real* GtkSocket XID to rdesktop (-X <xid>);
#   * the local shell (PACShell) spawns a live shell inside the terminal;
#   * the GUI reports no startup/spawn errors.
#
# Each run gets its own D-Bus session, so a normally running AsbruX instance
# does not block the test with the single-instance guard.
#
# Usage:
#   t/protocols/test_all_methods_e2e.sh [method ...]
#
# Environment:
#   ASBRU_SOURCE_CONFIG   config dir to copy (default: ~/.config/asbrux-cm)
#   WAIT                  seconds to wait for each connection (default: 12)
#   ASBRU_TEST_DIR        keep the work directory at this path
#   KEEP=1                do not delete the work directory on exit
#
# Requires: Linux, DISPLAY (X11 or Xwayland), perl, python3, dbus-launch.
set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
SOURCE_CONFIG=${ASBRU_SOURCE_CONFIG:-$HOME/.config/asbrux-cm}
WAIT=${WAIT:-12}
REQUESTED="$*"

die() { echo "ERROR: $*" >&2; exit 1; }

[ -x "$ROOT/asbrux-cm" ] || die "asbrux-cm not found in $ROOT"
[ -f "$SOURCE_CONFIG/asbru.yml" ] || die "no asbru.yml in $SOURCE_CONFIG"
command -v perl >/dev/null || die "perl not found"
command -v python3 >/dev/null || die "python3 not found"
command -v dbus-launch >/dev/null || die "dbus-launch not found (install dbus-x11)"
[ -n "${DISPLAY:-}" ] || die "DISPLAY is not set (X11 or Xwayland is required)"

if [ -n "${ASBRU_TEST_DIR:-}" ]; then
    WORK=$ASBRU_TEST_DIR
    mkdir -p "$WORK" || die "cannot create $WORK"
else
    WORK=$(mktemp -d "${TMPDIR:-/tmp}/asbrux-methods.XXXXXX") || die "mktemp failed"
fi
CFG=$WORK/cfg
BIN=$WORK/bin
LOGS=$WORK/logs
LOG=$WORK/stub.log
mkdir -p "$CFG" "$BIN" "$LOGS"
cp -a "$SOURCE_CONFIG/." "$CFG" || die "cannot copy $SOURCE_CONFIG"
rm -f "$CFG/asbru.nfreeze" "$CFG/asbru.freeze" "$CFG/asbru.dumper"
rm -f "$CFG/tmp"/* 2>/dev/null || true

APP_PID=
BUS_PID=
cleanup() {
    [ -n "$APP_PID" ] && kill "$APP_PID" 2>/dev/null
    [ -n "$BUS_PID" ] && kill "$BUS_PID" 2>/dev/null
    if [ "${KEEP:-0}" != 1 ] && [ -z "${ASBRU_TEST_DIR:-}" ]; then
        rm -rf "$WORK"
    else
        echo "Work directory kept: $WORK"
    fi
}
trap cleanup EXIT

echo "Repository: $ROOT"
echo "Config copy: $CFG"
echo "Work dir:    $WORK"

METHODS=$WORK/methods.tsv
python3 "$ROOT/t/protocols/gen_methods_config.py" "$CFG/asbru.yml" "$BIN" > "$METHODS" \
    || die "failed to generate test connections"

# One stub per client binary. It records its argv and exits after a short
# delay so the GUI has time to create its terminal/tab.
while IFS=$'\t' read -r tag uuid binary embed kind; do
    [ "$kind" = client ] || continue
    cat > "$BIN/$binary" <<'STUB'
#!/bin/sh
n=${0##*/}
{
    printf '%s' "$n"
    for a in "$@"; do printf ' [%s]' "$a"; done
    printf '\n'
} >> "$ASBRU_E2E_LOG"
if [ "$n" = vncviewer ] && [ "$1" = --help ]; then
    echo "TigerVNC viewer for X, version 1.15.0"
    exit 0
fi
sleep 1
exit 0
STUB
    chmod +x "$BIN/$binary"
done < "$METHODS"

export PATH="$BIN:$PATH"
export GDK_BACKEND=x11
export ASBRU_CFG="$CFG"
export ASBRU_DEBUG=1
export ASBRU_E2E_LOG="$LOG"

wanted() {
    [ -z "$REQUESTED" ] && return 0
    case " $REQUESTED " in *" $1 "*) return 0 ;; esac
    return 1
}

pass=0
fail=0
failed_tags=

while IFS=$'\t' read -r tag uuid binary embed kind; do
    wanted "$tag" || continue

    : > "$LOG"
    rm -f "$CFG/asbru.nfreeze"
    unset DBUS_SESSION_BUS_ADDRESS
    eval "$(dbus-launch --sh-syntax)"
    BUS_PID=$DBUS_SESSION_BUS_PID

    perl "$ROOT/asbrux-cm" --no-splash --start-uuid="$uuid" \
        >"$LOGS/$tag.out" 2>"$LOGS/$tag.err" </dev/null &
    APP_PID=$!

    sleep "$WAIT"
    child_comms=
    for child in $(ps --ppid "$APP_PID" -o pid= 2>/dev/null); do
        child_comms="$child_comms $(cat "/proc/$child/comm" 2>/dev/null)"
    done

    kill "$APP_PID" 2>/dev/null
    sleep 1
    kill -9 "$APP_PID" 2>/dev/null
    wait "$APP_PID" 2>/dev/null
    APP_PID=
    [ -n "$BUS_PID" ] && kill "$BUS_PID" 2>/dev/null
    BUS_PID=

    called=no
    if [ "$kind" = shell ]; then
        case " $child_comms " in
            *" bash "*|*" sh "*|*" dash "*|*" zsh "*) called=yes ;;
        esac
    elif grep -qE "^$binary( |$)" "$LOG"; then
        called=yes
    fi

    xid=-
    if [ "$tag" = rdesktop ]; then
        socket_xid=$(grep -o 'DIAG: Socket XID=[0-9]*' "$LOGS/$tag.err" | tail -1 | cut -d= -f2)
        client_xid=$(sed -n 's/.*\[-X\] \[\([0-9]*\)\].*/\1/p' "$LOG" | tail -1)
        if [ -n "$socket_xid" ] && [ "$socket_xid" = "$client_xid" ]; then
            xid="match($socket_xid)"
        else
            xid="MISMATCH socket=${socket_xid:-none} client=${client_xid:-none}"
        fi
    fi

    errors=$(grep -Ei \
        'already running|can.t locate|undefined subroutine|syntax error|unsupported connection method|spawn_sync failed|could not open socket|: not found' \
        "$LOGS/$tag.out" "$LOGS/$tag.err" | head -3)

    # The vnc stub reports itself as TigerVNC, so TightVNC-only switches must
    # have been translated ('-quality' -> '-QualityLevel=' etc.).
    if [ "$tag" = vnc ] && grep -qE '\[-quality\]|\[-encodings\]|\[-autopass\]' "$LOG"; then
        errors="${errors}VNC: TightVNC-only options were not translated"
    fi

    status=OK
    [ "$called" = yes ] || status=FAIL
    [ "$xid" = - ] || case "$xid" in match*) ;; *) status=FAIL ;; esac
    [ -z "$errors" ] || status=FAIL

    if [ "$status" = OK ]; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        failed_tags="$failed_tags $tag"
    fi

    printf '%-10s %-4s called=%-3s xid=%-18s' "$tag" "$status" "$called" "$xid"
    if [ "$kind" = shell ]; then
        printf ' shell=%s\n' "$(echo "$child_comms" | tr -s ' ' | sed 's/^ //')"
    else
        cmd=$(grep -E "^$binary( |$)" "$LOG" | head -1 \
            | sed -E 's/\[-p\] \[[^]]*\]/[-p] [***]/g; s#\[/p:\] \[[^]]*\]#[/p:] [***]#g')
        printf ' %s\n' "$cmd"
    fi
    if [ "$status" = FAIL ]; then
        [ -n "$errors" ] && echo "$errors" | sed 's/^/    /'
        echo "    logs: $LOGS/$tag.out $LOGS/$tag.err"
    fi
done < "$METHODS"

echo
if [ "$fail" -eq 0 ]; then
    echo "All methods passed ($pass)."
    exit 0
fi
echo "FAILED:$failed_tags ($pass passed, $fail failed)"
exit 1
