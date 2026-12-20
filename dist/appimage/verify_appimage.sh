#!/usr/bin/env bash

# CI-like verification for AsbruX-CM AppImage
# - Ensures perl has PT_INTERP set to /lib/ld-musl-x86_64.so.1 (musl) or /usr/glibc-compat/lib/ld-linux-x86-64.so.2 (glibc)
# - Ensures GTK loaders and immodules caches exist and reference ./usr/lib paths
# - Validates desktop and icon metadata (asbrux-cm.desktop present, Icon matches an icon file, .DirIcon present)

set -euo pipefail
IFS=$'\n\t'

APPIMG="${1:-}"
if [[ -z "${APPIMG}" || ! -f "${APPIMG}" ]]; then
  echo "Usage: $0 /path/to/AsbruX-CM.AppImage" >&2
  exit 2
fi

# Resolve to an absolute path: the script pushd's into a temp dir below, and a
# relative path would no longer resolve from there.
APPIMG="$(readlink -f "$APPIMG")"

need() { command -v "$1" >/dev/null 2>&1 || { echo "ERROR: '$1' not found in PATH" >&2; exit 3; }; }

need readelf || true

TMPDIR="$(mktemp -d)"
cleanup() { rm -rf "$TMPDIR"; }
trap cleanup EXIT

pushd "$TMPDIR" >/dev/null

"${APPIMG}" --appimage-extract >/dev/null 2>&1 || {
  echo "ERROR: Failed to extract AppImage (needs executable bit and compatible runtime)" >&2
  exit 4
}

ROOT="$TMPDIR/squashfs-root"
[[ -d "$ROOT" ]] || { echo "ERROR: squashfs-root not found after extraction" >&2; exit 4; }

PERL_BIN="$ROOT/usr/bin/perl"
[[ -e "$PERL_BIN" ]] || { echo "ERROR: perl not found at usr/bin/perl" >&2; exit 5; }

FILE_OUT="$(file -b "$PERL_BIN" 2>/dev/null || true)"
if echo "$FILE_OUT" | grep -qi 'ELF'; then
  if command -v readelf >/dev/null 2>&1; then
    if ! readelf -l "$PERL_BIN" | grep -qE "Requesting program interpreter: (/lib/ld-musl-x86_64.so.1|/usr/glibc-compat/lib/ld-linux-x86-64.so.2)"; then
      echo "ERROR: PT_INTERP for perl is not a known in-image loader (musl/glibc)" >&2
      readelf -l "$PERL_BIN" | sed 's/^/  /'
      exit 6
    fi
  else
    echo "WARN: readelf not available; skipping PT_INTERP check for perl" >&2
  fi
else
  echo "WARN: usr/bin/perl is not an ELF binary (file: $FILE_OUT); skipping PT_INTERP check" >&2
fi

# GTK caches
IMCACHE="$ROOT/usr/lib/gtk-3.0/3.0.0/immodules.cache"
LOADERSCACHE="$ROOT/usr/lib/gdk-pixbuf-2.0/2.10.0/loaders.cache"

[[ -f "$IMCACHE" ]] || { echo "ERROR: GTK immodules.cache not found" >&2; exit 7; }
[[ -f "$LOADERSCACHE" ]] || { echo "ERROR: GDK Pixbuf loaders.cache not found" >&2; exit 8; }

if ! grep -q "./usr/lib" "$IMCACHE"; then
  echo "ERROR: immodules.cache does not contain './usr/lib' paths (expected patched relative paths)" >&2
  head -n 5 "$IMCACHE" | sed 's/^/  /'
  exit 9
fi

if ! grep -q "./usr/lib" "$LOADERSCACHE"; then
  echo "ERROR: loaders.cache does not contain './usr/lib' paths (expected patched relative paths)" >&2
  head -n 5 "$LOADERSCACHE" | sed 's/^/  /'
  exit 10
fi

# Ensure libperl.so soname symlink exists in CORE
CORE_DIR="$ROOT/usr/lib/perl5/core_perl/CORE"
if [[ ! -e "$CORE_DIR/libperl.so" ]]; then
  echo "ERROR: libperl.so (soname) is missing in CORE; dynamic loading may fail" >&2
  ls -l "$CORE_DIR" | sed 's/^/  /' || true
  exit 11
fi

# Ensure Net::DBus is bundled (required for SNI tray integration)
PERL_LIB_DIRS=(
  "$ROOT/usr/lib/perl5"
  "$ROOT/usr/share/perl5"
  "$ROOT/usr/local/lib/perl5"
  "$ROOT/usr/local/share/perl5"
)
NET_DBUS_FOUND=0
for dir in "${PERL_LIB_DIRS[@]}"; do
  if [[ -d "$dir" ]]; then
    # Use find with -print -quit to check for Net/DBus.pm
    dbus_pm=$(find "$dir" -path "*/Net/DBus.pm" -print -quit 2>/dev/null || true)
    if [[ -n "$dbus_pm" ]]; then
      NET_DBUS_FOUND=1
      break
    fi
  fi
done

if [[ $NET_DBUS_FOUND -eq 0 ]]; then
  echo "ERROR: Net/DBus.pm not found in AppImage perl libraries" >&2
  echo "       Net::DBus is required for SNI tray integration on Wayland/Cosmic" >&2
  exit 15
fi

# Check for Net/DBus/Object.pm (used by PACTrayStatusNotifierItem)
NET_DBUS_OBJECT_FOUND=0
for dir in "${PERL_LIB_DIRS[@]}"; do
  if [[ -d "$dir" ]]; then
    dbus_object=$(find "$dir" -path "*/Net/DBus/Object.pm" -print -quit 2>/dev/null || true)
    if [[ -n "$dbus_object" ]]; then
      NET_DBUS_OBJECT_FOUND=1
      break
    fi
  fi
done

if [[ $NET_DBUS_OBJECT_FOUND -eq 0 ]]; then
  echo "ERROR: Net/DBus/Object.pm not found in AppImage perl libraries" >&2
  exit 15
fi

# Ensure Locale::gettext is bundled (required for UI translations; without it
# the interface silently stays English even with a saved ru/it language)
GETTEXT_FOUND=0
for dir in "${PERL_LIB_DIRS[@]}"; do
  if [[ -d "$dir" ]]; then
    gettext_pm=$(find "$dir" -path "*/Locale/gettext.pm" -print -quit 2>/dev/null || true)
    if [[ -n "$gettext_pm" ]]; then
      GETTEXT_FOUND=1
      break
    fi
  fi
done

if [[ $GETTEXT_FOUND -eq 0 ]]; then
  echo "ERROR: Locale/gettext.pm not found in AppImage perl libraries" >&2
  echo "       Locale::gettext is required for UI translations (res/locale catalogs)" >&2
  exit 16
fi

# Optional: presence of bundled busybox used by AppRun
if [[ ! -x "$ROOT/usr/bin/busybox" ]]; then
  echo "WARN: busybox not found (AppRun will fall back to system sh); not fatal" >&2
fi

echo "VERIFY PASS: AppImage integrity checks succeeded"

# Additional metadata checks
DESKTOP_FILE="$ROOT/asbrux-cm.desktop"
if [[ ! -f "$DESKTOP_FILE" ]]; then
  echo "ERROR: Desktop file 'asbrux-cm.desktop' not found at AppDir root" >&2
  exit 12
fi

ICON_KEY=$(grep -E '^Icon=' "$DESKTOP_FILE" | sed 's/^Icon=//')
if [[ -z "$ICON_KEY" ]]; then
  echo "ERROR: Icon key missing in asbrux-cm.desktop" >&2
  exit 13
fi

if [[ ! -f "$ROOT/${ICON_KEY}.png" && ! -f "$ROOT/${ICON_KEY}.svg" ]]; then
  echo "ERROR: Icon file '${ICON_KEY}.(png|svg)' not found at AppDir root" >&2
  ls -1 "$ROOT" | sed 's/^/  /' | head -n 50 || true
  exit 14
fi

if [[ ! -f "$ROOT/.DirIcon" ]]; then
  echo "WARN: .DirIcon not present (mount icon); not fatal" >&2
fi

echo "VERIFY PASS: Desktop and icon metadata OK (Icon=$ICON_KEY)"
