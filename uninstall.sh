#!/usr/bin/env bash
#
# uninstall.sh — remove the NVIDIA/Tesla P4 setup installed by install.sh and
# install-container-toolkit.sh, and restore the apt sources to their
# pre-install state.
#
# What it does:
#   1. Stops and disables nvidia-persistenced (and stops Docker)
#   2. Unloads the NVIDIA kernel modules
#   3. Purges the NVIDIA driver, CUDA toolkit, persistence daemon, and
#      container toolkit, then removes now-unneeded dependencies
#   4. Removes the NVIDIA Container Toolkit repo, signing key, and the
#      "nvidia" runtime entry from Docker's daemon.json
#   5. Restores the apt sources (exact restore if install.sh left a backup,
#      otherwise removes the contrib/non-free components it added)
#
# Usage:
#   sudo ./uninstall.sh            # interactive confirmation
#   sudo ./uninstall.sh -y         # no confirmation
#   sudo ./uninstall.sh --dry-run  # preview packages, files, and source edits
#
# Not removed (left in place, still generally useful): docker.io, dkms,
# build-essential, linux-headers, curl, ca-certificates, gnupg.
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
      echo "  --dry-run    preview packages, files, and source edits without changing anything"
      exit 0
      ;;
    *) die "unknown argument: $arg" ;;
  esac
done

if [[ ${EUID} -ne 0 ]]; then
  die "this script must run as root (try: sudo ./uninstall.sh)"
fi

# ---------------------------------------------------------------------------
# Shared helpers
# ---------------------------------------------------------------------------
BACKUP_DIR="/var/backups/tesla-p4-install"
BACKUP_TAR="${BACKUP_DIR}/apt-sources.orig.tar"

is_installed() {
  dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q '^install ok installed'
}

# Prints, for each line in $file that would lose a "contrib"/"non-free"
# component, the line before and after (used by --dry-run; no writes).
preview_removals() {
  local file="$1"
  awk '
    BEGIN { drop["contrib"] = 1; drop["non-free"] = 1 }
    /^[[:space:]]*Components:/ || /^[[:space:]]*(deb|deb-src)[[:space:]]/ {
      orig = $0
      out = ""
      for (i = 1; i <= NF; i++) {
        if (drop[$i]) continue
        out = (out == "" ? "" : out " ") $i
      }
      if (out != orig) {
        printf "    %s\n    -> %s\n", orig, out
      }
      next
    }
  ' "${file}"
}

# --dry-run: list everything the real uninstall would do, change nothing.
dry_run() {
  log "Dry run — nothing will be removed or modified."

  echo
  echo "Packages that would be purged:"
  local pkgs=() pkg
  for pkg in nvidia-driver nvidia-smi nvidia-cuda-toolkit nvidia-persistenced nvidia-container-toolkit; do
    if is_installed "$pkg"; then
      echo "  - $pkg"
      pkgs+=("$pkg")
    fi
  done
  if (( ${#pkgs[@]} == 0 )); then
    echo "  (none of the NVIDIA metapackages are installed)"
  else
    echo
    log "Simulating the purge:"
    DEBIAN_FRONTEND=noninteractive apt-get purge --simulate -y "${pkgs[@]}" || true
    echo
    log "Simulating the dependency cleanup (autoremove --purge):"
    DEBIAN_FRONTEND=noninteractive apt-get autoremove --purge --simulate -y || true
  fi

  echo
  echo "Repo / keyring files that would be removed:"
  local repo_found=0 f
  for f in /etc/apt/sources.list.d/nvidia-container-toolkit.list \
           /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg \
           /etc/apt/keyrings/nvidia-container-toolkit-keyring.gpg; do
    if [[ -e "${f}" ]]; then
      echo "  - ${f}"
      repo_found=1
    fi
  done
  if [[ -f /etc/docker/daemon.json ]] && grep -q '"nvidia"' /etc/docker/daemon.json; then
    echo "  - /etc/docker/daemon.json (would remove the 'nvidia' runtime entry)"
    repo_found=1
  fi
  [[ ${repo_found} -eq 0 ]] && echo "  (none present)"

  echo
  echo "Apt source edits that would be reverted:"
  if [[ -f "${BACKUP_TAR}" ]]; then
    echo "  Would restore the original sources saved by install.sh:"
    echo "    ${BACKUP_TAR}"
  else
    local src_found=0 out
    for f in /etc/apt/sources.list.d/*.sources; do
      [[ -e "${f}" ]] || continue
      out="$(preview_removals "${f}")"
      if [[ -n "${out}" ]]; then
        printf '  %s\n%s\n' "${f}" "${out}"
        src_found=1
      fi
    done
    if [[ -f /etc/apt/sources.list ]] && grep -Eq '^[[:space:]]*Components:' /etc/apt/sources.list; then
      out="$(preview_removals /etc/apt/sources.list)"
      if [[ -n "${out}" ]]; then
        printf '  %s\n%s\n' "/etc/apt/sources.list" "${out}"
        src_found=1
      fi
    fi
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
      [[ -e "${f}" ]] || continue
      out="$(preview_removals "${f}")"
      if [[ -n "${out}" ]]; then
        printf '  %s\n%s\n' "${f}" "${out}"
        src_found=1
      fi
    done
    [[ ${src_found} -eq 0 ]] && echo "  (no contrib/non-free components to remove)"
  fi

  echo
  log "Services that would be stopped: nvidia-persistenced, docker"
  log "Kernel modules that would be unloaded: nvidia, nvidia_modeset, nvidia_drm, nvidia_uvm"

  echo
  log "Dry run complete — the system was not modified."
}

if [[ $DRY_RUN -eq 1 ]]; then
  dry_run
  exit 0
fi

# ---------------------------------------------------------------------------
# Confirmation
# ---------------------------------------------------------------------------
if [[ $ASSUME_YES -eq 0 ]]; then
  warn "This will remove the NVIDIA driver, CUDA toolkit, persistence daemon,"
  warn "and container toolkit, and revert your apt sources."
  read -r -p "Continue? [y/N] " answer || die "aborted (no input)"
  [[ "$answer" =~ ^[Yy]$ ]] || die "aborted"
fi

# ---------------------------------------------------------------------------
# Stop services and unload the kernel modules
# ---------------------------------------------------------------------------
log "Stopping services"
systemctl stop nvidia-persistenced docker 2>/dev/null || true
systemctl disable nvidia-persistenced 2>/dev/null || true

log "Unloading NVIDIA kernel modules"
for m in nvidia_uvm nvidia_drm nvidia_modeset nvidia; do
  rmmod "$m" 2>/dev/null || true
done

# ---------------------------------------------------------------------------
# Purge packages
# ---------------------------------------------------------------------------
log "Purging NVIDIA driver, CUDA toolkit, persistence daemon, and container toolkit"
pkgs=()
for pkg in nvidia-driver nvidia-smi nvidia-cuda-toolkit nvidia-persistenced nvidia-container-toolkit; do
  is_installed "$pkg" && pkgs+=("$pkg")
done

if (( ${#pkgs[@]} > 0 )); then
  DEBIAN_FRONTEND=noninteractive apt-get purge -y "${pkgs[@]}"
else
  log "No NVIDIA packages are installed — nothing to purge"
fi

log "Removing now-unneeded dependencies"
DEBIAN_FRONTEND=noninteractive apt-get autoremove --purge -y

# ---------------------------------------------------------------------------
# Remove the container-toolkit repo and Docker runtime config
# ---------------------------------------------------------------------------
log "Removing the NVIDIA Container Toolkit repository and signing key"
rm -f /etc/apt/sources.list.d/nvidia-container-toolkit.list
rm -f /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
rm -f /etc/apt/keyrings/nvidia-container-toolkit-keyring.gpg

if [[ -f /etc/docker/daemon.json ]]; then
  log "Removing the 'nvidia' runtime from /etc/docker/daemon.json"
  python3 - /etc/docker/daemon.json <<'PY'
import json, sys
path = sys.argv[1]
try:
    with open(path) as f:
        cfg = json.load(f)
except (OSError, ValueError):
    raise SystemExit(0)
runtimes = cfg.get("runtimes")
if isinstance(runtimes, dict):
    runtimes.pop("nvidia", None)
    if not runtimes:
        cfg.pop("runtimes", None)
    with open(path, "w") as f:
        json.dump(cfg, f, indent=2)
        f.write("\n")
PY
fi

# ---------------------------------------------------------------------------
# Restore apt sources
# ---------------------------------------------------------------------------
# Removes the exact tokens "contrib" and "non-free" from Component/deb lines,
# keeping "main" and "non-free-firmware" (the vanilla Debian defaults).
remove_added_components() {
  local file="$1"
  awk '
    BEGIN { drop["contrib"] = 1; drop["non-free"] = 1 }
    /^[[:space:]]*Components:/ || /^[[:space:]]*(deb|deb-src)[[:space:]]/ {
      out = ""
      for (i = 1; i <= NF; i++) {
        if (drop[$i]) continue
        out = (out == "" ? "" : out " ") $i
      }
      print out
      next
    }
    { print }
  ' "${file}" > "${file}.new" && mv "${file}.new" "${file}"
}

log "Restoring apt sources"
if [[ -f "${BACKUP_TAR}" ]]; then
  tar -C /etc/apt -xf "${BACKUP_TAR}"
  log "Restored the original sources saved by install.sh (${BACKUP_TAR})"
else
  warn "No source backup found; removing the contrib/non-free components that install.sh adds"
  for f in /etc/apt/sources.list.d/*.sources; do
    [[ -e "${f}" ]] || continue
    remove_added_components "${f}"
  done
  if [[ -f /etc/apt/sources.list ]] && grep -Eq '^[[:space:]]*Components:' /etc/apt/sources.list; then
    remove_added_components /etc/apt/sources.list
  fi
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
    [[ -e "${f}" ]] || continue
    remove_added_components "${f}"
  done
fi

# ---------------------------------------------------------------------------
# Refresh package lists and wrap up
# ---------------------------------------------------------------------------
log "Refreshing package lists"
apt-get update || warn "apt-get update failed (network?) — run it manually later"

echo
log "Done. NVIDIA packages and configuration have been removed."
printf '  %s\n' \
  "Reboot to finish: systemctl reboot" \
  "" \
  "Left in place on purpose (remove manually if unwanted):" \
  "  docker.io  dkms  build-essential  linux-headers-*" \
  "  curl  ca-certificates  gnupg"
