#!/usr/bin/env bash
#
# pin.sh — pin the NVIDIA driver + CUDA toolkit to their Debian 13 (trixie)
# versions, so a future trixie → forky release upgrade does not replace them
# with versions that no longer support the Tesla P4 (Pascal).
#
# How it works:
#   1. Adds a dedicated trixie sources file, so the old packages stay fetchable
#      after the main sources move to forky.
#   2. Adds apt preferences that pin the NVIDIA/CUDA package families to the
#      trixie release at priority 1001 (forcing the old versions to win over
#      forky's newer ones).
#
# Why apt pinning instead of `apt-mark hold`:
#   - A hold only covers the named packages, not the many dependency libraries
#     (libcudart*, libcublas*, libnvidia-*, ...) that would still upgrade.
#   - Pinning to the trixie *release* (not a specific version) keeps working as
#     long as trixie packages exist, instead of breaking when one version
#     leaves the archive.
#
# This is a STOPGAP, not a permanent fix:
#   - The 550 driver / CUDA 12.4 stop receiving security fixes once trixie
#     reaches end-of-life.
#   - The DKMS module may fail to build against forky's newer kernels.
#   - Dependency drift between pinned and unpinned packages is possible.
# Only use it when you must keep a Pascal GPU alive across the upgrade, and
# re-run ./verify.sh afterwards.
#
# Usage:
#   sudo ./pin.sh          # pin to trixie NVIDIA versions
#   sudo ./pin.sh --undo   # remove the pin and the trixie sources entry
set -euo pipefail

log()  { printf '\033[1;32m[pin]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warning]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

SOURCES_FILE="/etc/apt/sources.list.d/trixie-nvidia.sources"
PREFS_FILE="/etc/apt/preferences.d/nvidia-p4-pin"

# NVIDIA/CUDA package families to keep on trixie. apt matches these as globs.
PIN_GLOBS="nvidia-* libnvidia-* libcuda* libcublas* libcufft* libcurand* libcusolver* libcusparse* libcupti* libcufile* libcuinj* libaccinj* libnpp* libnvblas* libnvfatbin* libnvjitlink* libnvjpeg* libnvrtc* libnvtoolsext* libnvvm* libnvoptix* libegl-nvidia* libgl1-nvidia* libgles-nvidia* libglx-nvidia* libnvcuvid* firmware-nvidia-gsp xserver-xorg-video-nvidia nsight-compute* nsight-systems* gds-tools"

UNDO=0
for arg in "$@"; do
  case "$arg" in
    -u|--undo) UNDO=1 ;;
    -h|--help) echo "Usage: $0 [--undo]"; exit 0 ;;
    *) die "unknown argument: $arg" ;;
  esac
done

[[ ${EUID} -eq 0 ]] || die "run as root: sudo ./pin.sh"

if [[ $UNDO -eq 1 ]]; then
  log "Removing the NVIDIA pin"
  rm -f "${PREFS_FILE}" "${SOURCES_FILE}"
  apt-get update || warn "apt-get update failed (network?)"
  log "Pin removed. NVIDIA packages will again track the default archives."
  exit 0
fi

# Reuse the main archive URI from the existing debian.sources (covers custom
# mirrors); fall back to the canonical redirector.
main_uri="$(awk '/^[[:space:]]*URIs:/ { sub(/^[[:space:]]*URIs:[[:space:]]*/, ""); print; exit }' /etc/apt/sources.list.d/debian.sources 2>/dev/null || true)"
[[ -n "${main_uri}" ]] || main_uri="http://deb.debian.org/debian"

warn "This pins NVIDIA packages to Debian 13 (trixie) to preserve Pascal support."
warn "See the header of this script for the limitations."

log "Adding a dedicated trixie source for NVIDIA packages (${main_uri})"
cat > "${SOURCES_FILE}" <<EOF
# Kept so Debian 13 NVIDIA packages remain available across a trixie -> forky
# upgrade. Managed by pin.sh; remove with: sudo ./pin.sh --undo
Types: deb
URIs: ${main_uri}
Suites: trixie trixie-updates
Components: main contrib non-free non-free-firmware

Types: deb
URIs: http://security.debian.org/debian-security
Suites: trixie-security
Components: main contrib non-free non-free-firmware
EOF

log "Writing apt preferences (${PREFS_FILE})"
{
  echo "# Pin NVIDIA/CUDA packages to Debian 13 (trixie) to keep Pascal support."
  echo "# Managed by pin.sh; remove with: sudo ./pin.sh --undo"
  for codename in trixie trixie-updates trixie-security; do
    echo
    echo "Package: ${PIN_GLOBS}"
    echo "Pin: release n=${codename}"
    echo "Pin-Priority: 1001"
  done
} > "${PREFS_FILE}"

log "Refreshing package lists"
apt-get update || warn "apt-get update failed (network?)"

log "Current pin results (candidate should be a trixie version):"
apt-cache policy nvidia-driver nvidia-cuda-toolkit 2>/dev/null || true

echo
log "Pin is active. NVIDIA packages will stay on their trixie versions."
printf '  %s\n' \
  "Run this BEFORE the trixie -> forky upgrade, then re-verify afterwards:" \
  "  ./verify.sh" \
  "" \
  "Remove the pin any time with:" \
  "  sudo ./pin.sh --undo"
