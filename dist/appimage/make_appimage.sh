#!/bin/bash

# This file should be ran from the project's root directory as cwd.

SCRIPT_DIR="$(dirname "$(readlink -f "$0")")"

# http://redsymbol.net/articles/unofficial-bash-strict-mode/ ;)
set -euo pipefail
IFS=$'\n\t'

# Too much output can't hurt, it's Bash.
set -x

# Select container engine: CONTAINER_ENGINE override wins (CI pins it per
# matrix leg); otherwise prefer docker, fallback to podman.
ENGINE="${CONTAINER_ENGINE:-}"
if [ -n "$ENGINE" ]; then
	if ! command -v "$ENGINE" >/dev/null 2>&1; then
		echo "Error: CONTAINER_ENGINE='$ENGINE' is set but '$ENGINE' was not found in PATH." >&2
		exit 1
	fi
else
	if command -v docker >/dev/null 2>&1; then
		ENGINE="docker"
	elif command -v podman >/dev/null 2>&1; then
		ENGINE="podman"
	else
		echo "Error: neither docker nor podman found in PATH. Install one to build AppImage." >&2
		exit 1
	fi
fi

echo "Using container engine: $ENGINE" >&2

# Clean local build outputs to keep context minimal
rm -rf "${SCRIPT_DIR}/build" || true
mkdir -p "${SCRIPT_DIR}/build"

$ENGINE build --tag=asbrux-cm-appimage-maker --file=dist/appimage/Dockerfile .

CIDFILE_PATH="${SCRIPT_DIR}/build/appimage-maker.cid"

rm -f "${CIDFILE_PATH}"

RUN_PRIV="--privileged=true"
# Podman often doesn't require --privileged for this flow; keep for docker only
if [ "$ENGINE" = "podman" ]; then
	RUN_PRIV=""
fi

$ENGINE run --cidfile "${CIDFILE_PATH}" $RUN_PRIV -i asbrux-cm-appimage-maker /bin/sh < "${SCRIPT_DIR}/container_make_appimage.sh"

CONTAINER_ID="$(cat "${CIDFILE_PATH}")"
rm -f "${CIDFILE_PATH}"

APPIMAGE_DESTINATION="${SCRIPT_DIR}/build/AsbruX-CM.AppImage"

rm -f "${APPIMAGE_DESTINATION}"
$ENGINE cp "${CONTAINER_ID}:/AsbruX-CM.AppImage" "${APPIMAGE_DESTINATION}"

$ENGINE rm "${CONTAINER_ID}" >/dev/null 2>&1 || true

chmod a+x "${APPIMAGE_DESTINATION}"

# Optional post-build verification
if [[ -x "${SCRIPT_DIR}/verify_appimage.sh" ]]; then
	echo "Running AppImage verification..." >&2
	"${SCRIPT_DIR}/verify_appimage.sh" "${APPIMAGE_DESTINATION}" || {
		echo "AppImage verification failed" >&2
		exit 1
	}
fi
