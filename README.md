# tesla-p4-install

Scripts to set up an NVIDIA **Tesla P4** on a vanilla **Debian 13 (trixie)**
server. Everything installs from Debian's own repositories (plus NVIDIA's
container-toolkit repo, only if you opt into Docker support) — no `.run`
installer and no driver downloads needed.

## Why this works

The Tesla P4 is a **Pascal** GPU (compute capability `6.1`, PCI ID `1BB3`).
Debian 13 happens to ship a combination that still supports it:

| Component            | Debian 13 package            | Version            |
| -------------------- | ---------------------------- | ------------------ |
| Kernel driver        | `nvidia-driver`              | 550.163.01         |
| Management tools     | `nvidia-smi`                 | 550.163.01         |
| CUDA toolkit         | `nvidia-cuda-toolkit`        | 12.4.1 (CUDA 12.4) |
| Persistence daemon   | `nvidia-persistenced`        | 550.163.01         |

NVIDIA's R590+ drivers no longer list the Tesla P4, while R580 is the last
compatible branch. CUDA 13.0 also dropped pre-Turing offline compilation, so
Debian's CUDA 12.4 / driver 550 pairing remains the supported default in this
repository. No version pinning is required for a fresh Debian 13 install; a
plain `apt install` picks the Debian-supported versions.

## Requirements

- Debian 13 (trixie), x86_64
- The Tesla P4 physically installed and visible to the OS
- Root access (sudo)
- Internet access

## Quick start

```bash
sudo ./install.sh
```

That installs the driver, CUDA toolkit, and the persistence daemon, then
verifies the card is detected. Reboot when it finishes:

```bash
sudo systemctl reboot
```

## What each script does

### `install.sh`

1. Preflight: verifies the Tesla P4 is present (via `lspci`, or sysfs as a
   fallback), warns if UEFI Secure Boot is enabled (the DKMS module is
   unsigned), and confirms kernel headers are installable for the running
   kernel.
2. Enables the `contrib`, `non-free`, and `non-free-firmware` apt components
   (a default Debian install only enables `main` + `non-free-firmware`, and
   the NVIDIA packages live across the others).
3. Installs kernel headers + build tools, the NVIDIA 550 driver, CUDA 12.4,
   `nvidia-smi`, and `nvidia-persistenced`.
4. Enables and starts `nvidia-persistenced`, which keeps the driver loaded and
   the GPU initialized between jobs (avoids re-initialization latency).
5. Loads the kernel module and prints the detected GPU.

Run `sudo ./install.sh --force` to skip the GPU-presence and kernel-header
preflight checks — useful for pre-staging the packages on a host before the
card is physically installed.

Run `sudo ./install.sh --dry-run` to print the apt source edits and the exact
package set that would be installed, without changing the system — apt resolves
against a temporary copy of your sources, so `/etc/apt` and `/var/lib/apt` are
left untouched.

### `install-container-toolkit.sh` (optional)

Adds GPU support inside Docker:

- Installs the `docker.io` engine from Debian.
- Adds NVIDIA's official repository and installs `nvidia-container-toolkit`
  (this one package is *not* shipped by Debian).
- Configures Docker to use the NVIDIA runtime and restarts the daemon.

```bash
sudo ./install-container-toolkit.sh
```

### `verify.sh`

Runs an end-to-end check of the whole setup:

1. Driver: `nvidia-smi`, GPU identity (expects "Tesla P4"), persistence mode.
2. CUDA: compiles a tiny `sm_61` vector-add sample and runs it on the GPU.
3. Docker: runs `nvidia-smi` inside a CUDA container with `--gpus all`.

```bash
./verify.sh                    # run everything
./verify.sh --skip-docker      # skip the image pull
./verify.sh --skip-cuda        # skip the compile/run sample
```

### `test-latest-compatible.sh` (optional R580 experiment)

NVIDIA's R580 release notes explicitly list the Tesla P4 as a supported Pascal
GPU. **R580 is the last compatible driver branch**, and NVIDIA currently lists
`580.178.04` as its latest release. This script lets you inspect the host,
preview the plan, or attempt a headless proprietary R580 installation using
NVIDIA's exact official runfile:
`NVIDIA-Linux-x86_64-580.178.04.run`. NVIDIA's R580 documentation validates
Debian 12 rather than Debian 13, so this remains an experimental Debian 13
compatibility test. Using the direct runfile also avoids the rolling CUDA
repository's SHA-1 key binding, which newer Debian `apt`/`sqv` versions reject:

```bash
bash ./test-latest-compatible.sh                 # inspect the current host
bash ./test-latest-compatible.sh --dry-run        # show the planned test
sudo bash ./test-latest-compatible.sh --install  # install R580; never reboots
sudo bash ./test-latest-compatible.sh --verify   # run after reboot
```

The install mode changes the host driver, so use it only when you are
prepared to test an alternate installation. It uses NVIDIA's proprietary
kernel module with DKMS and `--no-opengl-files`, because the P4 is pre-Turing
and this project targets headless compute. The script requires Debian 13
(trixie), amd64, a detected P4, matching kernel headers, DKMS, GCC, Make, and
cURL. It checks the runfile's embedded archive integrity before installation,
does not reboot automatically, and does not bypass Secure Boot signature
checks. If `nouveau` is currently loaded, the script writes a blacklist file,
rebuilds the initramfs, and stops before downloading the driver; reboot, then
run `--install` again. After the NVIDIA installation finishes, reboot once more
and run `--verify`; that checks the active
R580 driver and runs the CUDA sample from `verify.sh` when the toolkit and
persistence daemon are already present. NVIDIA installs `nvidia-uninstall` for
rollback; do not run the repository-based `uninstall.sh` expecting it to remove
this runfile installation.

### `uninstall.sh`

Removes everything the other scripts installed and reverts the system:

- Stops `nvidia-persistenced`, unloads the kernel modules.
- Purges the driver, CUDA toolkit, persistence daemon, and container toolkit
  (plus now-unneeded dependencies via `autoremove --purge`).
- Removes the NVIDIA container-toolkit repo, its signing key, and the `nvidia`
  runtime entry from Docker's `daemon.json`.
- Restores the apt sources. `install.sh` saves a snapshot of the original
  sources on first run, which `uninstall.sh` restores exactly; without a
  snapshot it removes the `contrib`/`non-free` components it added, leaving the
  vanilla `main` + `non-free-firmware` defaults.

```bash
sudo ./uninstall.sh            # interactive confirmation
sudo ./uninstall.sh -y         # no confirmation
sudo ./uninstall.sh --dry-run  # preview packages, files, and source edits
```

`--dry-run` simulates the purge and `autoremove`, lists every repo file it
would remove, and shows the apt source lines it would revert — without
changing anything.

It leaves `docker.io`, `dkms`, `build-essential`, and the kernel headers in
place (they are generic and may be used elsewhere).

### `pin.sh` (optional — for the trixie → forky upgrade)

Pins the NVIDIA driver and CUDA toolkit to their Debian 13 versions so a major
distro upgrade can't replace them with versions that dropped Pascal support:

- Adds a dedicated `trixie` sources file so the old packages stay fetchable
  after the main sources move to forky.
- Adds `/etc/apt/preferences.d/nvidia-p4-pin`, pinning the whole NVIDIA/CUDA
  package family to the `trixie` release at priority 1001. Pinning the release
  (rather than `apt-mark hold`ing individual packages) also covers the many
  dependency libraries and keeps working as long as trixie packages exist.

```bash
sudo ./pin.sh          # run before upgrading trixie -> forky
sudo ./pin.sh --undo   # remove the pin
```

**This is a stopgap.** The 550 driver / CUDA 12.4 stop receiving security fixes
once trixie reaches end-of-life, and the DKMS module may fail to build against
forky's newer kernels — re-run `./verify.sh` after the upgrade to check.

## Verifying the install

```bash
./verify.sh                    # automated end-to-end check
```

Manual equivalents:

```bash
nvidia-smi                     # should show "Tesla P4"
nvidia-smi -L                  # list GPUs
nvidia-smi -q -d PERSISTENCE   # "Persistence Mode: Enabled"
nvcc --version                 # CUDA compiler from the toolkit
```

Docker test (after the optional script):

```bash
docker run --rm --gpus all nvidia/cuda:12.4.1-base-ubuntu22.04 nvidia-smi
```

## Notes

- **Reboot after install.** DKMS builds the kernel module during `install.sh`,
  but a reboot is the reliable way to ensure `nouveau` is fully out of the
  picture. If `nvidia-smi` already works without a reboot, you're fine.
- **Debian updates.** Trixie keeps the driver on the 550 branch and CUDA on
  12.4 for the whole release, so routine `apt upgrade`s won't drop Pascal
  support. Kernel point releases are handled by DKMS; `linux-headers-amd64` is
  installed so headers track new kernels automatically. The only time to
  consider pinning is a future major distro upgrade (trixie → forky).
- **Compiling for the P4.** Target compute capability 6.1:
  `nvcc -arch=sm_61 ...` (or `-gencode arch=compute_61,code=sm_61`).
- **CUDA layout.** Debian installs `nvcc` on your `PATH`. Some third-party
  build tools look for a `CUDA_HOME`; if so, set `export CUDA_HOME=/usr`.
- **Leaner headless install.** If you want to skip X/GL/Vulkan and the CUDA
  docs/nsight tools, add `--no-install-recommends` to the `apt-get install`
  line in `install.sh`.
- **Persistence mode.** `nvidia-persistenced` sets persistence mode at boot;
  it is the recommended setup for datacenter GPUs doing intermittent work.
- **Not included.** vGPU (needs a vGPU hypervisor/license) and the
  `.run`-based driver. This is a plain, apt-managed compute setup.
