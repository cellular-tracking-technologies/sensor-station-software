#!/bin/bash
# CTT OTA hook: make sure qmicli (libqmi-utils) is present for the cellular watchdog.
#
# ctt-modem-watchdog records the modem's QMI answer before every recovery step on a
# Quectel EC25: "qmi=timeout" while the AT port still answers is the direct signature
# of the hung-QMI-firmware failure (V3023D36E56A, 2026-10-10). Without qmicli the
# watchdog still works and just records qmi=na.
#
# Best-effort and never fatal:
#   - only when qmicli is missing, and only on a Quectel station (the Telit ECM path
#     has no QMI) — except in an image bake, where it is installed for every image;
#   - pinned to the INSTALLED libqmi-glib5 version, so apt can never upgrade
#     ModemManager's QMI library under a running field station; if that exact
#     version is not in the repo we skip rather than pull a newer library;
#   - tries the cached package lists first (no download), and refreshes them at most
#     once a week, so a station on a metered cellular link does not re-download the
#     apt lists on every OTA.

source "${CTT_HOOK_LIB:-$(dirname "$(readlink -f "$0")")/../_lib.sh}"
require_root

if command -v qmicli >/dev/null 2>&1; then
  log_info "qmicli present"; exit 0
fi
if [ -z "${CTT_BUILD_MODE:-}" ] && ! lsusb -d 2c7c:0125 >/dev/null 2>&1; then
  log_info "no Quectel modem; qmicli not needed"; exit 0
fi

QMI_VER="$(dpkg-query -W -f='${Version}' libqmi-glib5 2>/dev/null)"
if [ -z "$QMI_VER" ]; then
  log_warn "libqmi-glib5 not installed; not installing libqmi-utils"; exit 0
fi
PKG="libqmi-utils=$QMI_VER"
apt_qmi() { DEBIAN_FRONTEND=noninteractive timeout 300 apt-get install -y --no-install-recommends "$PKG" >/dev/null 2>&1; }

if apt_qmi; then log_info "installed $PKG"; exit 0; fi

STAMP=/var/lib/ctt-modem-watchdog/apt-update-attempted
mkdir -p "$(dirname "$STAMP")"
if [ -z "${CTT_BUILD_MODE:-}" ] && [ -n "$(find "$STAMP" -mtime -7 2>/dev/null)" ]; then
  log_info "$PKG not in cached lists; apt list refresh already tried this week, skipping"; exit 0
fi
touch "$STAMP"
if timeout 300 apt-get update >/dev/null 2>&1 && apt_qmi; then
  log_info "installed $PKG"
else
  log_warn "could not install $PKG (no network, or that version is gone from the repo); watchdog runs without QMI probes"
fi
exit 0
