# tesla-p4-install

Install and verify an NVIDIA **Tesla P4** on a **Debian 13 (trixie)** server.

The default workflow uses NVIDIA's official **580.178.04** Linux runfile: the
newest driver branch that officially lists the Pascal-based Tesla P4. This
exact setup has been verified on Debian 13 with a P4 reporting driver
`580.178.04` and compute capability `6.1`.

> NVIDIA's R580 documentation validates Debian 12 rather than Debian 13, so
> Debian 13 support remains an empirical compatibility setup. R590 and newer
> driver branches no longer list the Tesla P4.

## Requirements

- Debian 13 (trixie), x86_64
- Tesla P4 physically installed and visible to the OS
- Root access
- Internet access
- Matching kernel headers, DKMS, GCC, Make, and cURL

## Quick start

```bash
sudo bash ./install.sh
```

The installer:

1. Detects the Tesla P4.
2. Checks for the required build tools and matching kernel headers.
3. Disables the conflicting `nouveau` driver when needed, rebuilds initramfs,
   and stops for a reboot before continuing.
4. Downloads NVIDIA's official `NVIDIA-Linux-x86_64-580.178.04.run` runfile.
5. Checks the runfile's embedded archive integrity.
6. Installs the proprietary driver with DKMS and without OpenGL/X files:
   `--silent --dkms --no-opengl-files`.

It never reboots automatically. Reboot after the installer completes:

```bash
sudo reboot
```

Then verify the active driver and P4:

```bash
sudo bash ./install.sh --verify
# or
nvidia-smi
```

Expected core output:

```text
Tesla P4, 580.178.04, 6.1
```

## Scripts

### `install.sh` — default R580.178.04 installer

```bash
sudo bash ./install.sh              # install the R580 driver
sudo bash ./install.sh --dry-run    # inspect the install plan
sudo bash ./install.sh --verify     # verify after reboot
```

If `nouveau` is loaded, `install.sh` writes
`/etc/modprobe.d/nvidia-installer-disable-nouveau.conf`, rebuilds initramfs,
and exits before downloading the driver. Reboot, then rerun `sudo bash ./install.sh`.

The driver is a runfile installation, so rollback uses NVIDIA's installer:

```bash
sudo bash ./uninstall.sh
# or: sudo nvidia-uninstall
```

### `uninstall.sh` — default R580 runfile remover

Removes the NVIDIA runfile installation with `nvidia-uninstall`, restores the
Nouveau blacklist configuration created by `install.sh`, rebuilds initramfs,
and asks you to reboot.

```bash
sudo bash ./uninstall.sh
sudo bash ./uninstall.sh --dry-run
```

### `verify.sh` — extended checks

`install.sh --verify` confirms that the P4 operates on R580. `verify.sh` adds
optional CUDA compilation and Docker checks, but requires a CUDA toolkit and
`nvidia-persistenced`; those are not included in the headless R580 runfile
installation.

```bash
./verify.sh --skip-cuda --skip-docker
```

### `install-container-toolkit.sh` — optional Docker GPU support

Adds Docker GPU support after the driver is working:

```bash
sudo ./install-container-toolkit.sh
```

It installs Docker, adds NVIDIA's container-toolkit repository, configures the
NVIDIA Docker runtime, and restarts Docker. Then test GPU access in a container:

```bash
docker run --rm --gpus all nvidia/cuda:12.4.1-base-ubuntu22.04 nvidia-smi
```

## Notes

- **Secure Boot:** The R580 runfile builds a kernel module. If Secure Boot is
  enabled, its module must be signed by a key trusted by the kernel before it
  can load. The installer warns about this but does not bypass signature checks.
- **CUDA toolkit:** `nvidia-smi` reporting `CUDA Version: 13.0` identifies the
  maximum CUDA driver API level; it does not install `nvcc`. CUDA 13 no longer
  supports offline compilation for Pascal (`sm_61`), so use a CUDA 12.x toolkit
  if you need to compile P4-targeted code locally.
- **Persistence mode:** The default R580 runfile install does not add
  `nvidia-persistenced`. Install and configure it separately if your workload
  needs persistence mode.
- **Routine updates:** The R580 runfile is not managed by `apt`; avoid blindly
  replacing it with R590+ packages, which do not support the Tesla P4.
