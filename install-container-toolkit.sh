#!/usr/bin/env bash
#
# install-container-toolkit.sh — add Docker + the NVIDIA Container Toolkit so
# containers can access the Tesla P4.
#
# Run this AFTER install.sh. The Docker engine comes from Debian's own
# docker.io package; nvidia-container-toolkit is not packaged by Debian, so it
# is installed from NVIDIA's official repository.
#
# Usage:  sudo ./install-container-toolkit.sh
set -euo pipefail

log()  { printf '\033[1;32m[container]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warning]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

if [[ ${EUID} -ne 0 ]]; then
  die "this script must run as root (try: sudo ./install-container-toolkit.sh)"
fi

if ! command -v nvidia-smi >/dev/null 2>&1; then
  die "nvidia-smi not found — run ./install.sh first"
fi

# ---------------------------------------------------------------------------
# Docker engine + prerequisites
# ---------------------------------------------------------------------------
log "Updating package lists"
apt-get update

log "Installing Docker and prerequisites"
DEBIAN_FRONTEND=noninteractive apt-get install -y \
  ca-certificates \
  curl \
  gnupg \
  docker.io

# ---------------------------------------------------------------------------
# NVIDIA Container Toolkit repository
# ---------------------------------------------------------------------------
log "Adding the NVIDIA Container Toolkit repository"
curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
  | gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg

curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
  | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
  | tee /etc/apt/sources.list.d/nvidia-container-toolkit.list >/dev/null

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y nvidia-container-toolkit

# ---------------------------------------------------------------------------
# Configure the Docker runtime and restart the daemon
# ---------------------------------------------------------------------------
log "Configuring Docker to use the NVIDIA runtime"
nvidia-ctk runtime configure --runtime=docker

systemctl enable --now docker
systemctl restart docker

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------
echo
log "Done. To use the GPU in a container:"
printf '  %s\n' \
  "docker run --rm --gpus all nvidia/cuda:12.4.1-base-ubuntu22.04 nvidia-smi" \
  "" \
  "Note: add your user to the 'docker' group to avoid sudo:" \
  "  sudo usermod -aG docker \$USER   # then log out and back in"
