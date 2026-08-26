#!/usr/bin/env bash
#
# test-latest-compatible.sh — check or install the newest NVIDIA driver branch
# that officially supports the Tesla P4.
#
# NVIDIA's R580 branch is the last branch that lists the Tesla P4. This script
# uses NVIDIA's exact 580.178.04 Linux runfile and its proprietary kernel module
# (not nvidia-open, which is not appropriate for a Pascal GPU). NVIDIA's R580
# documentation validates Debian 12 rather than Debian 13, so this remains an
# experimental Debian 13 compatibility test.
#
# Modes:
#   ./test-latest-compatible.sh              # inspect hardware/current driver
#   ./test-latest-compatible.sh --dry-run    # show the planned R580 test
#   sudo ./test-latest-compatible.sh --install
#   sudo ./test-latest-compatible.sh --verify # verify R580 after reboot
#
# --install downloads and runs NVIDIA's installer, but never reboots
# automatically. Reboot before running --verify.
set -euo pipefail

DRIVER_BRANCH="580"
LATEST_COMPATIBLE_RELEASE="580.178.04"
DRIVER_RUNFILE="NVIDIA-Linux-x86_64-${LATEST_COMPATIBLE_RELEASE}.run"
DRIVER_URL="https://us.download.nvidia.com/tesla/${LATEST_COMPATIBLE_RELEASE}/${DRIVER_RUNFILE}"
MODE="check"
ASSUME_YES=0

log()  { printf '\033[1;32m[test-580]\033[0m %s\n' "$*"; }
info() { printf '\033[1;34m[test-580]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[test-580]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[test-580]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage: $0 [--dry-run|--install|--verify] [--yes]

Modes:
  (default)   Check for a Tesla P4 and report the current driver
  --dry-run   Show the R580 plan without changing the system
  --install   Download and run NVIDIA's exact R580 headless installer
  --verify    Verify the active R580 driver; run the full CUDA test when available

Options:
  --yes       Skip the confirmation prompt for --install
EOF
}

for arg in "$@"; do
  case "$arg" in
    --dry-run) MODE="dry-run" ;;
    --install) MODE="install" ;;
    --verify) MODE="verify" ;;
    --yes) ASSUME_YES=1 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $arg (try --help)" ;;
  esac
done

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

check_platform() {
  [[ -r /etc/os-release ]] || die "cannot identify the operating system"
  # shellcheck disable=SC1091
  . /etc/os-release

  if [[ ${ID:-} != "debian" || ${VERSION_CODENAME:-} != "trixie" ]]; then
    die "this test targets Debian 13 (trixie); detected ${ID:-unknown} ${VERSION_CODENAME:-unknown}"
  fi
  [[ "$(dpkg --print-architecture 2>/dev/null || true)" == "amd64" ]] || \
    die "the NVIDIA Debian repository test currently supports amd64 only"
}

has_p4() {
  if command -v lspci >/dev/null 2>&1; then
    lspci -d 10de:1bb3 2>/dev/null | grep -q .
    return
  fi

  local device
  for device in /sys/bus/pci/devices/*/; do
    [[ -r "${device}vendor" && -r "${device}device" ]] || continue
    if [[ "$(<"${device}vendor")" == "0x10de" && "$(<"${device}device")" == "0x1bb3" ]]; then
      return 0
    fi
  done
  return 1
}

check_p4() {
  info "Checking for NVIDIA Tesla P4 (PCI ID 10de:1bb3)"
  has_p4 || die "Tesla P4 not detected"
  log "Tesla P4 detected"
}

show_current_driver() {
  if ! command -v nvidia-smi >/dev/null 2>&1; then
    info "nvidia-smi is not installed; no active NVIDIA driver to report"
    return 0
  fi

  local current
  if current="$(nvidia-smi --query-gpu=name,driver_version,compute_cap \
      --format=csv,noheader 2>/dev/null)" && [[ -n "${current}" ]]; then
    info "Current GPU / driver / compute capability:"
    printf '  %s\n' "${current}"
  else
    warn "nvidia-smi is installed, but the NVIDIA driver is not currently responding"
  fi
}

show_plan() {
  echo
  info "R${DRIVER_BRANCH} is the newest NVIDIA branch that officially supports the Tesla P4."
  info "NVIDIA currently lists ${LATEST_COMPATIBLE_RELEASE} as the latest R${DRIVER_BRANCH} release."
  info "The planned proprietary, headless installer is:"
  printf '  %s\n' \
    "${DRIVER_RUNFILE}" \
    "--silent --dkms --no-opengl-files"
  info "Download: ${DRIVER_URL}"
  warn "NVIDIA validates this runfile on Debian 12, not Debian 13; success on trixie is empirical."
  warn "This is an upgrade test, not an isolated container test: it changes the host driver."
}

prepare_nouveau() {
  if ! lsmod | awk '$1 == "nouveau" { found = 1 } END { exit !found }'; then
    return 0
  fi

  warn "The Nouveau kernel driver is loaded and conflicts with NVIDIA's driver."
  log "Writing the Nouveau blacklist for the next boot"
  cat > /etc/modprobe.d/nvidia-installer-disable-nouveau.conf <<'EOF'
# Managed by test-latest-compatible.sh for the NVIDIA Tesla P4 driver test.
blacklist nouveau
options nouveau modeset=0
EOF

  log "Rebuilding the initramfs"
  update-initramfs -u
  die "Nouveau has been disabled for the next boot. Reboot, then re-run: sudo $0 --install"
}

check_prerequisites() {
  local command_name
  for command_name in curl dkms gcc make; do
    command -v "${command_name}" >/dev/null 2>&1 || \
      die "${command_name} is required by the NVIDIA runfile installer"
  done

  [[ -e "/lib/modules/$(uname -r)/build" ]] || \
    die "kernel headers for $(uname -r) are required; install linux-headers-$(uname -r) first"

  if command -v mokutil >/dev/null 2>&1 && \
      mokutil --sb-state 2>/dev/null | grep -qi 'enabled'; then
    warn "Secure Boot is enabled; the runfile may need a trusted module-signing key before the driver can load."
  fi
}

verify_active() {
  local driver_version gpu_info

  command -v nvidia-smi >/dev/null 2>&1 || die "nvidia-smi is not installed"
  driver_version="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader,nounits 2>/dev/null \
    | head -n 1 | tr -d '[:space:]')" || true
  [[ "${driver_version}" == ${DRIVER_BRANCH}.* ]] || \
    die "active NVIDIA driver is ${driver_version:-unavailable}, not R${DRIVER_BRANCH}"

  gpu_info="$(nvidia-smi --query-gpu=name,driver_version,compute_cap \
    --format=csv,noheader 2>/dev/null)" || \
    die "nvidia-smi could not query the GPU"
  printf '%s\n' "${gpu_info}"
  grep -qi "Tesla P4" <<<"${gpu_info}" || die "active GPU is not a Tesla P4"
  log "Tesla P4 is operating with NVIDIA driver ${driver_version}"

  if [[ -x "${SCRIPT_DIR}/verify.sh" ]] && command -v nvcc >/dev/null 2>&1 \
      && systemctl list-unit-files nvidia-persistenced.service >/dev/null 2>&1; then
    log "Running the existing CUDA verification (Docker check skipped)"
    bash "${SCRIPT_DIR}/verify.sh" --skip-docker
  else
    info "Driver verification passed; full CUDA/persistence verification was skipped"
    info "Install the CUDA toolkit and nvidia-persistenced separately if that test is required"
  fi
}

if [[ "${MODE}" == "verify" ]]; then
  check_platform
  check_p4
  verify_active
  exit 0
fi

check_platform
check_p4
show_current_driver

if [[ "${MODE}" == "dry-run" ]]; then
  show_plan
  echo
  info "No files, package lists, or packages were changed."
  exit 0
fi

if [[ "${MODE}" == "check" ]]; then
  echo
  info "The exact NVIDIA runfile target is ${LATEST_COMPATIBLE_RELEASE}."
  info "Use --install to download, integrity-check, and run it."
  exit 0
fi

[[ ${EUID} -eq 0 ]] || die "--install must run as root (try: sudo $0 --install)"

if [[ -f /etc/apt/preferences.d/nvidia-p4-pin ]]; then
  die "the existing Debian NVIDIA pin is active; run 'sudo ./pin.sh --undo' before this test"
fi

show_plan
echo
if [[ ${ASSUME_YES} -eq 0 ]]; then
  read -r -p "Install the R${DRIVER_BRANCH} test driver on this host? [y/N] " answer || die "aborted (no input)"
  [[ "${answer}" =~ ^[Yy]$ ]] || die "aborted"
fi

check_prerequisites
prepare_nouveau

workdir="$(mktemp -d)"
trap 'rm -rf "${workdir}"' EXIT
runfile="${workdir}/${DRIVER_RUNFILE}"

log "Downloading NVIDIA's exact ${LATEST_COMPATIBLE_RELEASE} runfile"
curl -fL --retry 3 -o "${runfile}" "${DRIVER_URL}"

log "Checking runfile integrity"
sh "${runfile}" --check

log "Installing the proprietary R${DRIVER_BRANCH} headless driver with DKMS"
sh "${runfile}" --silent --dkms --no-opengl-files

echo
log "R${DRIVER_BRANCH} ${LATEST_COMPATIBLE_RELEASE} installer completed."
log "A reboot is required before testing the new kernel module."
printf '  %s\n' \
  "1. Reboot the host" \
  "2. Run: sudo $0 --verify" \
  "3. To remove this runfile installation later: sudo nvidia-uninstall"
