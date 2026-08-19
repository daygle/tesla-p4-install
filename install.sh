#!/usr/bin/env bash
#
# install.sh — Install and configure an NVIDIA Tesla P4 on a vanilla
# Debian 13 (trixie) server.
#
# The Tesla P4 is a Pascal GPU (compute capability 6.1). Debian 13 ships the
# NVIDIA 550 driver and the CUDA 12.4 toolkit, both of which still support
# Pascal (CUDA 13 dropped pre-Turing GPUs), so everything comes straight from
# Debian's own repositories — no NVIDIA .run installer and no third-party repo.
#
# What this script does:
#   1. Preflight: verifies the Tesla P4 is present, warns about Secure Boot,
#      and confirms kernel headers are installable for the running kernel
#   2. Enables the contrib / non-free / non-free-firmware apt components
#   3. Installs the NVIDIA driver, CUDA toolkit, and the persistence daemon
#   4. Starts the persistence daemon (keeps the GPU initialized)
#   5. Loads the kernel module and verifies the card is visible
#
# Usage:  sudo ./install.sh [--force] [--dry-run]
#
#   --force    skip the GPU-presence and kernel-header preflight checks, e.g.
#              to pre-stage the packages on a host before the card is installed
#   --dry-run  print the source edits and package plan without changing anything
#
# A reboot is recommended after the first run.
set -euo pipefail

log()  { printf '\033[1;32m[install]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warning]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

FORCE=0
DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    -f|--force) FORCE=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help)
      echo "Usage: $0 [--force] [--dry-run]"
      echo "  --force    skip the GPU-presence and kernel-header preflight checks"
      echo "  --dry-run  print the source edits and package plan without changing the system"
      exit 0
      ;;
    *) die "unknown argument: $arg (try --help)" ;;
  esac
done

# Detects the Tesla P4 (PCI 10de:1bb3) using lspci, or sysfs when pciutils is
# not installed. Dies when no NVIDIA GPU is present; warns if a different
# NVIDIA GPU is present.
preflight_gpu() {
  if command -v lspci >/dev/null 2>&1; then
    local p4 any
    p4="$(lspci -d 10de:1bb3 2>/dev/null || true)"
    any="$(lspci -d 10de: 2>/dev/null || true)"
    if [[ -n "${p4}" ]]; then
      log "Tesla P4 detected:"
      printf '%s\n' "${p4}"
    elif [[ -n "${any}" ]]; then
      warn "No Tesla P4 found, but another NVIDIA GPU is present:"
      printf '%s\n' "${any}"
      warn "Continuing anyway (this script is tuned for the P4)."
    else
      die "No NVIDIA GPU detected. Verify the Tesla P4 is seated and powered, then re-run."
    fi
  else
    local found=0 d
    for d in /sys/bus/pci/devices/*/; do
      if [[ "$(cat "${d}vendor" 2>/dev/null)" == "0x10de" && "$(cat "${d}device" 2>/dev/null)" == "0x1bb3" ]]; then
        found=1
        break
      fi
    done
    if [[ $found -eq 1 ]]; then
      log "Tesla P4 detected (via sysfs)"
    else
      die "No Tesla P4 detected (and lspci is unavailable). Verify the card, then re-run."
    fi
  fi
}

# Warns (does not abort) when UEFI Secure Boot is enabled, because the
# DKMS-built nvidia module is unsigned and will not load without signing.
preflight_secure_boot() {
  local enabled=0
  if command -v mokutil >/dev/null 2>&1; then
    mokutil --sb-state 2>/dev/null | grep -qi 'enabled' && enabled=1
  else
    local sb="/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c"
    if [[ -r "${sb}" ]] && [[ "$(tail -c 1 "${sb}" 2>/dev/null | od -An -t u1 | tr -d ' ')" == "1" ]]; then
      enabled=1
    fi
  fi
  if [[ $enabled -eq 1 ]]; then
    warn "Secure Boot appears to be enabled. The DKMS-built nvidia module is unsigned and may not load."
    warn "  Either disable Secure Boot in firmware, or sign the module with your MOK key."
  else
    log "Secure Boot: not detected as enabled"
  fi
}

# ---------------------------------------------------------------------------
# Guardrails
# ---------------------------------------------------------------------------
if [[ ${EUID} -ne 0 ]]; then
  die "this script must run as root (try: sudo ./install.sh)"
fi

if [[ -r /etc/os-release ]]; then
  # shellcheck disable=SC1091
  . /etc/os-release
  if [[ ${ID:-} != "debian" ]]; then
    warn "expected Debian, detected ID=${ID:-unknown}; continuing anyway"
  fi
  if [[ ${VERSION_CODENAME:-} != "trixie" ]]; then
    warn "expected Debian 13 (trixie), detected ${VERSION_CODENAME:-unknown}; continuing anyway"
  fi
fi

# ---------------------------------------------------------------------------
# Preflight: hardware and firmware checks
# ---------------------------------------------------------------------------
if [[ $DRY_RUN -eq 1 || $FORCE -eq 1 ]]; then
  warn "skipping the GPU presence check (--dry-run or --force)"
else
  log "Preflight: checking for the Tesla P4"
  preflight_gpu
fi

log "Preflight: checking Secure Boot"
preflight_secure_boot

# ---------------------------------------------------------------------------
# Enable apt components
#
# A default Debian 13 install only enables "main" and "non-free-firmware".
# The NVIDIA packages are spread across contrib (nvidia-persistenced) and
# non-free (nvidia-driver, nvidia-cuda-toolkit), so we add those components to
# any existing sources without disturbing what is already configured.
# ---------------------------------------------------------------------------
REQUIRED_COMPONENTS="contrib non-free non-free-firmware"

# Appends any missing component to every line matching $2 in file $1.
add_missing_components() {
  local file="$1" line_pattern="$2"
  awk -v needed="${REQUIRED_COMPONENTS}" -v pat="${line_pattern}" '
    $0 ~ pat {
      m = split(needed, req, /[[:space:]]+/)
      for (i = 1; i <= m; i++) {
        if ($0 !~ ("(^|[[:space:]])" req[i] "([[:space:]]|$)")) {
          $0 = $0 " " req[i]
        }
      }
    }
    { print }
  ' "${file}" > "${file}.new" && mv "${file}.new" "${file}"
}

# Prints, for each matching line in $file, how it would change if the required
# components were added (used by --dry-run; reads nothing, writes nothing).
preview_components() {
  local file="$1" line_pattern="$2"
  awk -v needed="${REQUIRED_COMPONENTS}" -v pat="${line_pattern}" '
    $0 ~ pat {
      orig = $0
      m = split(needed, req, /[[:space:]]+/)
      for (i = 1; i <= m; i++) {
        if ($0 !~ ("(^|[[:space:]])" req[i] "([[:space:]]|$)")) {
          $0 = $0 " " req[i]
        }
      }
      if ($0 != orig) {
        printf "    %s\n    -> %s\n", orig, $0
      }
    }
  ' "${file}"
}

# --dry-run: show the plan (source edits + package set) without touching the
# system. apt resolves packages against a temporary copy of the sources, so
# /etc/apt and /var/lib/apt are never modified.
dry_run() {
  log "Dry run — nothing will be installed or modified."

  echo
  echo "Apt source edits that would be made (enabling contrib/non-free/non-free-firmware):"
  local found=0 f out
  for f in /etc/apt/sources.list.d/*.sources; do
    [[ -e "${f}" ]] || continue
    out="$(preview_components "${f}" '^[[:space:]]*Components:')"
    if [[ -n "${out}" ]]; then
      printf '  %s\n%s\n' "${f}" "${out}"
      found=1
    fi
  done
  if [[ -f /etc/apt/sources.list ]] && grep -Eq '^[[:space:]]*Components:' /etc/apt/sources.list; then
    out="$(preview_components /etc/apt/sources.list '^[[:space:]]*Components:')"
    if [[ -n "${out}" ]]; then
      printf '  %s\n%s\n' "/etc/apt/sources.list" "${out}"
      found=1
    fi
  fi
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
    [[ -e "${f}" ]] || continue
    out="$(preview_components "${f}" '^[[:space:]]*(deb|deb-src)[[:space:]]')"
    if [[ -n "${out}" ]]; then
      printf '  %s\n%s\n' "${f}" "${out}"
      found=1
    fi
  done
  if [[ ${found} -eq 0 ]]; then
    echo "  (none needed — contrib/non-free/non-free-firmware are already enabled)"
  fi

  # Temporary copy of the sources with the edits applied, so apt can resolve
  # the packages without touching /etc/apt or /var/lib/apt.
  DRY_TMPDIR="$(mktemp -d)"
  trap 'rm -rf "${DRY_TMPDIR}"' EXIT
  mkdir -p "${DRY_TMPDIR}/parts" "${DRY_TMPDIR}/lists"
  : > "${DRY_TMPDIR}/sources.list"
  [[ -f /etc/apt/sources.list ]] && cp /etc/apt/sources.list "${DRY_TMPDIR}/sources.list"
  [[ -d /etc/apt/sources.list.d ]] && cp /etc/apt/sources.list.d/* "${DRY_TMPDIR}/parts/" 2>/dev/null || true

  add_missing_components "${DRY_TMPDIR}/sources.list" '^[[:space:]]*Components:'
  add_missing_components "${DRY_TMPDIR}/sources.list" '^[[:space:]]*(deb|deb-src)[[:space:]]'
  for f in "${DRY_TMPDIR}"/parts/*; do
    [[ -e "${f}" ]] || continue
    add_missing_components "${f}" '^[[:space:]]*Components:'
    add_missing_components "${f}" '^[[:space:]]*(deb|deb-src)[[:space:]]'
  done

  local aptopts=(
    -o "Dir::Etc::sourcelist=${DRY_TMPDIR}/sources.list"
    -o "Dir::Etc::sourceparts=${DRY_TMPDIR}/parts"
    -o "Dir::State::lists=${DRY_TMPDIR}/lists"
  )

  echo
  log "Refreshing package lists (temporary location only)"
  apt-get update "${aptopts[@]}" || die "apt-get update failed (see output above)"

  echo
  log "Simulating install of the driver/CUDA packages:"
  DEBIAN_FRONTEND=noninteractive apt-get install --simulate -y "${aptopts[@]}" \
    linux-headers-"$(uname -r)" \
    linux-headers-amd64 \
    build-essential \
    dkms \
    nvidia-driver \
    nvidia-smi \
    nvidia-cuda-toolkit \
    nvidia-persistenced

  echo
  log "Dry run complete — the system was not modified."
}

if [[ $DRY_RUN -eq 1 ]]; then
  dry_run
  exit 0
fi

# Snapshot the original apt sources so uninstall.sh can restore them exactly.
# Created only on the first run; re-running install.sh keeps the true original.
BACKUP_DIR="/var/backups/tesla-p4-install"
BACKUP_TAR="${BACKUP_DIR}/apt-sources.orig.tar"
if [[ ! -f "${BACKUP_TAR}" ]]; then
  mkdir -p "${BACKUP_DIR}"
  snapshot_paths=()
  [[ -f /etc/apt/sources.list ]] && snapshot_paths+=(sources.list)
  [[ -d /etc/apt/sources.list.d ]] && snapshot_paths+=(sources.list.d)
  if (( ${#snapshot_paths[@]} > 0 )); then
    tar -C /etc/apt -cf "${BACKUP_TAR}" "${snapshot_paths[@]}"
    log "Original apt sources saved to ${BACKUP_TAR}"
  fi
fi

log "Enabling contrib / non-free / non-free-firmware apt components"

# deb822 format (the Debian 13 default)
for f in /etc/apt/sources.list.d/*.sources; do
  [[ -e "${f}" ]] || continue
  add_missing_components "${f}" '^[[:space:]]*Components:'
done
if [[ -f /etc/apt/sources.list ]] && grep -Eq '^[[:space:]]*Components:' /etc/apt/sources.list; then
  add_missing_components /etc/apt/sources.list '^[[:space:]]*Components:'
fi

# classic one-line format (legacy / user-added files)
for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
  [[ -e "${f}" ]] || continue
  add_missing_components "${f}" '^[[:space:]]*(deb|deb-src)[[:space:]]'
done

# ---------------------------------------------------------------------------
# Install the driver, CUDA toolkit, and persistence daemon
# ---------------------------------------------------------------------------
log "Updating package lists"
apt-get update

if [[ $DRY_RUN -eq 1 || $FORCE -eq 1 ]]; then
  warn "skipping the kernel-headers check (--dry-run or --force)"
elif [[ -e "/lib/modules/$(uname -r)/build" ]]; then
  log "Kernel headers for $(uname -r) are already installed"
elif ! apt-get install --simulate -y "linux-headers-$(uname -r)" >/dev/null 2>&1; then
  die "cannot install linux-headers-$(uname -r): the running kernel's headers are not in the repository. Run 'apt full-upgrade' and reboot, then re-run this script."
fi

log "Installing NVIDIA driver, CUDA toolkit, and persistence daemon"
DEBIAN_FRONTEND=noninteractive apt-get install -y \
  linux-headers-"$(uname -r)" \
  linux-headers-amd64 \
  build-essential \
  dkms \
  nvidia-driver \
  nvidia-smi \
  nvidia-cuda-toolkit \
  nvidia-persistenced

# ---------------------------------------------------------------------------
# Persistence mode
#
# nvidia-persistenced keeps the driver loaded and the GPU initialized between
# jobs, which avoids the latency/state issues common with datacenter GPUs.
# ---------------------------------------------------------------------------
log "Enabling and starting nvidia-persistenced"
systemctl enable --now nvidia-persistenced

# ---------------------------------------------------------------------------
# Load the module and verify
# ---------------------------------------------------------------------------
log "Loading the NVIDIA kernel module"
if ! modprobe nvidia 2>/dev/null; then
  warn "could not load the nvidia module right now; a reboot is usually required"
fi

if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1; then
  log "GPU detected:"
  nvidia-smi -L
else
  warn "nvidia-smi did not report a GPU yet; reboot, then run: nvidia-smi"
fi

echo
log "Done. Next steps:"
printf '  %s\n' \
  "1. Reboot (recommended): systemctl reboot" \
  "2. Verify: nvidia-smi  and  nvcc --version" \
  "3. For GPU access inside Docker: sudo ./install-container-toolkit.sh"
