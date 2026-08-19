#!/usr/bin/env bash
#
# verify.sh — end-to-end verification of the Tesla P4 setup.
#
# Runs three checks:
#   1. Driver:        nvidia-smi, GPU identity, persistence mode
#   2. CUDA:          compiles a tiny sm_61 (Pascal) vector-add sample and runs
#                     it on the GPU
#   3. Docker:        runs nvidia-smi inside a CUDA container with --gpus all
#
# Usage:
#   ./verify.sh                 # run everything
#   ./verify.sh --skip-cuda     # skip the compile/run sample
#   ./verify.sh --skip-docker   # skip the Docker test (avoids the image pull)
#
# Exits non-zero if any executed check fails. Skipped checks do not fail.
set -euo pipefail

CUDA_TEST_IMAGE="nvidia/cuda:12.4.1-base-ubuntu22.04"
SKIP_CUDA=0
SKIP_DOCKER=0
FAILURES=0

info() { printf '\033[1;34m[*]\033[0m %s\n' "$*"; }
pass() { printf '\033[1;32m[PASS]\033[0m %s\n' "$*"; }
skip() { printf '\033[1;33m[SKIP]\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; FAILURES=$((FAILURES + 1)); }

usage() {
  cat <<EOF
Usage: $0 [--skip-cuda] [--skip-docker] [-h|--help]
EOF
}

for arg in "$@"; do
  case "$arg" in
    --skip-cuda)   SKIP_CUDA=1 ;;
    --skip-docker) SKIP_DOCKER=1 ;;
    -h|--help)     usage; exit 0 ;;
    *)             fail "unknown argument: $arg"; usage; exit 1 ;;
  esac
done

echo "Tesla P4 verification"
echo "====================="
echo

# ---------------------------------------------------------------------------
# 1. Driver
# ---------------------------------------------------------------------------
info "1/3 — NVIDIA driver"

if ! command -v nvidia-smi >/dev/null 2>&1; then
  fail "nvidia-smi not found — run ./install.sh first"
  echo
  exit 1
fi

if ! nvidia-smi -L >/dev/null 2>&1; then
  fail "nvidia-smi could not enumerate GPUs (driver not loaded? try rebooting)"
  echo
  exit 1
fi

nvidia-smi -L

if nvidia-smi -L | grep -qi "P4"; then
  pass "Tesla P4 detected"
else
  fail "Tesla P4 not detected (this script targets the P4 specifically)"
fi

nvidia-smi --query-gpu=name,driver_version,memory.total,compute_cap \
  --format=csv,noheader

if nvidia-smi -q -d PERSISTENCE | grep -q 'Persistence Mode.*: Enabled'; then
  pass "Persistence mode is enabled"
else
  fail "Persistence mode is disabled — run: systemctl enable --now nvidia-persistenced"
fi

echo

# ---------------------------------------------------------------------------
# 2. CUDA
# ---------------------------------------------------------------------------
info "2/3 — CUDA (compile + run an sm_61 sample)"

if [[ $SKIP_CUDA -eq 1 ]]; then
  skip "CUDA sample skipped (--skip-cuda)"
else
  if ! command -v nvcc >/dev/null 2>&1; then
    fail "nvcc not found — install the toolkit with: sudo apt install nvidia-cuda-toolkit"
  else
    nvcc --version

    tmpdir="$(mktemp -d)"
    trap 'rm -rf "$tmpdir"' EXIT

    cat > "$tmpdir/vector_add.cu" <<'CUDA_EOF'
#include <stdio.h>
#include <stdlib.h>
#include <cuda_runtime.h>

__global__ void vectorAdd(const float *a, const float *b, float *c, int n) {
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < n) c[i] = a[i] + b[i];
}

int main() {
    const int n = 1 << 20; /* 1,048,576 elements */
    const size_t bytes = n * sizeof(float);

    float *a = (float *)malloc(bytes);
    float *b = (float *)malloc(bytes);
    float *c = (float *)malloc(bytes);
    if (!a || !b || !c) { fprintf(stderr, "host malloc failed\n"); return 1; }
    for (int i = 0; i < n; ++i) { a[i] = 1.0f; b[i] = 2.0f; }

    float *d_a = nullptr, *d_b = nullptr, *d_c = nullptr;
    cudaError_t err;
    if ((err = cudaMalloc((void **)&d_a, bytes)) != cudaSuccess ||
        (err = cudaMalloc((void **)&d_b, bytes)) != cudaSuccess ||
        (err = cudaMalloc((void **)&d_c, bytes)) != cudaSuccess) {
        fprintf(stderr, "cudaMalloc: %s\n", cudaGetErrorString(err)); return 1;
    }
    if ((err = cudaMemcpy(d_a, a, bytes, cudaMemcpyHostToDevice)) != cudaSuccess ||
        (err = cudaMemcpy(d_b, b, bytes, cudaMemcpyHostToDevice)) != cudaSuccess) {
        fprintf(stderr, "cudaMemcpy(H2D): %s\n", cudaGetErrorString(err)); return 1;
    }

    const int threads = 256;
    const int blocks = (n + threads - 1) / threads;
    vectorAdd<<<blocks, threads>>>(d_a, d_b, d_c, n);
    if ((err = cudaGetLastError()) != cudaSuccess) {
        fprintf(stderr, "kernel launch: %s\n", cudaGetErrorString(err)); return 1;
    }
    if ((err = cudaDeviceSynchronize()) != cudaSuccess) {
        fprintf(stderr, "cudaDeviceSynchronize: %s\n", cudaGetErrorString(err)); return 1;
    }
    if ((err = cudaMemcpy(c, d_c, bytes, cudaMemcpyDeviceToHost)) != cudaSuccess) {
        fprintf(stderr, "cudaMemcpy(D2H): %s\n", cudaGetErrorString(err)); return 1;
    }

    int bad = 0;
    for (int i = 0; i < n; ++i) if (c[i] != 3.0f) ++bad;
    if (bad != 0) {
        fprintf(stderr, "vector add FAILED: %d/%d elements incorrect\n", bad, n);
        return 1;
    }

    printf("vector add OK: %d elements (1.0 + 2.0 == 3.0)\n", n);

    cudaFree(d_a); cudaFree(d_b); cudaFree(d_c);
    free(a); free(b); free(c);
    return 0;
}
CUDA_EOF

    info "Compiling with: nvcc -arch=sm_61 --allow-unsupported-compiler"
    if nvcc -arch=sm_61 --allow-unsupported-compiler \
        -o "$tmpdir/vector_add" "$tmpdir/vector_add.cu" 2>"$tmpdir/nvcc.log"; then
      pass "sm_61 sample compiled"
    else
      cat "$tmpdir/nvcc.log" >&2
      fail "sm_61 sample failed to compile"
    fi

    if [[ -x "$tmpdir/vector_add" ]] && "$tmpdir/vector_add"; then
      pass "sm_61 sample ran correctly on the GPU"
    elif [[ -x "$tmpdir/vector_add" ]]; then
      fail "sm_61 sample ran but reported an error"
    fi
  fi
fi

echo

# ---------------------------------------------------------------------------
# 3. Docker
# ---------------------------------------------------------------------------
info "3/3 — Docker + NVIDIA Container Toolkit"

if [[ $SKIP_DOCKER -eq 1 ]]; then
  skip "Docker test skipped (--skip-docker)"
elif ! command -v docker >/dev/null 2>&1; then
  skip "docker not installed — run ./install-container-toolkit.sh for GPU-in-Docker"
elif ! docker info >/dev/null 2>&1; then
  fail "docker daemon not accessible — try sudo, or add your user to the 'docker' group"
elif ! docker info --format '{{json .Runtimes}}' 2>/dev/null | grep -q '"nvidia"'; then
  fail "NVIDIA runtime not configured for Docker — run ./install-container-toolkit.sh"
else
  info "Running nvidia-smi inside ${CUDA_TEST_IMAGE} (downloads the image on first run)"
  if out="$(docker run --rm --gpus all "$CUDA_TEST_IMAGE" nvidia-smi 2>&1)"; then
    printf '%s\n' "$out"
    if grep -qi "P4" <<<"$out"; then
      pass "GPU is visible inside a container (--gpus all works)"
    else
      fail "container ran, but the Tesla P4 was not visible in its nvidia-smi output"
    fi
  else
    printf '%s\n' "$out" >&2
    fail "GPU test container failed to run"
  fi
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo
if [[ $FAILURES -eq 0 ]]; then
  pass "All executed checks passed."
else
  fail "$FAILURES check(s) failed."
fi

exit $((FAILURES > 0 ? 1 : 0))
