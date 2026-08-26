#!/usr/bin/env bash
#
# uninstall.sh — remove the NVIDIA R580 runfile installation created by
# install.sh and restore the Nouveau blacklist configuration.
#
# Usage:
#   sudo ./uninstall.sh            # interactive confirmation
#   sudo ./uninstall.sh -y         # no confirmation
#   sudo ./uninstall.sh --dry-run  # show the plan without changing anything
#
# This script targets the default NVIDIA .run installation.
set -euo pipefail

log()  { printf '\033[1;32m[uninstall]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warning]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

ASSUME_YES=0
DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    -y|--yes) ASSUME_YES=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help)
      echo "Usage: $0 [-y|--yes] [--dry-run]"
      echo "  -y, --yes    skip the confirmation prompt"
      echo "  --dry-run    preview the runfile removal without changing anything"
      exit 0
      ;;
    *) die "unknown argument: $arg" ;;
  esac
done

[[ ${EUID} -eq 0 ]] || die "this script must run as root (try: sudo ./uninstall.sh)"

NOUVEAU_BLACKLIST="/etc/modprobe.d/nvidia-installer-disable-nouveau.conf"

if [[ $DRY_RUN -eq 1 ]]; then
  log "Dry run — nothing will be removed or modified."
  if command -v nvidia-uninstall >/dev/null 2>&1; then
    echo "  Would run: nvidia-uninstall --silent"
  else
    echo "  nvidia-uninstall is not installed; no NVIDIA runfile driver is detected"
  fi
  [[ -f "${NOUVEAU_BLACKLIST}" ]] && \
    echo "  Would remove: ${NOUVEAU_BLACKLIST} and rebuild the initramfs"
  exit 0
fi

command -v nvidia-uninstall >/dev/null 2>&1 || \
  die "nvidia-uninstall not found; this does not look like a runfile installation"

if [[ $ASSUME_YES -eq 0 ]]; then
  warn "This will remove the NVIDIA runfile driver and restore the Nouveau blacklist configuration."
  read -r -p "Continue? [y/N] " answer || die "aborted (no input)"
  [[ "${answer}" =~ ^[Yy]$ ]] || die "aborted"
fi

log "Removing the NVIDIA runfile driver"
nvidia-uninstall --silent

if [[ -f "${NOUVEAU_BLACKLIST}" ]]; then
  log "Restoring the Nouveau module configuration"
  rm -f "${NOUVEAU_BLACKLIST}"
  update-initramfs -u
fi

echo
log "Done. Reboot before loading another graphics driver."
