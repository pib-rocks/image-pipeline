# PIB image pipeline

The PIB image pipeline turns a working Raspberry Pi SD card into a reusable image template for deployment or distribution. It captures the card, removes known credentials, personal state, and device-specific identifiers, shrinks the filesystems and image, and compresses the result. The original card is read-only throughout processing.

The standard offline template keeps the installed PIB system, containers, models, and caches needed to start and recover without internet access. It is ready to write to a new card. On first boot, Raspberry Pi OS completes its first-boot setup, expands the root filesystem, and applies the network and other settings selected in Raspberry Pi Imager. Write it to a separate card and complete the [first-boot checks](OPERATIONS.md#first-boot-verification) before distributing it as a ready-to-use system. The cleanup preserves the existing `pib` password hash and does not detect arbitrary secrets in retained files. In particular, `/home/pib/app/.update/deployments.json` is kept for compact-mode recovery and can contain credentials; review it before distribution.

## Two ways to prepare a template

- [linux/](linux/README.md) and [pib-backend/](pib-backend/README.md) contain the simplified workflow based on the [Confluence article](https://pib-rocks.atlassian.net/wiki/spaces/kb/pages/940638209/Raspberry+Pi+Image+Compression+and+Distribution). Prepare and shut down the robot, then run the Linux host script with its card connected. The host captures with dd, shrinks with PiShrink and compresses with Zstandard.
- [wsl/](wsl/PROCESS-FLOW.txt) contains the optimized image workflow. It runs on the processing host, sanitizing a copy-on-write snapshot. No script needs to run on the robot. Windows PowerShell coordinates WSL and USB attachment; Linux tools perform image processing.

The Windows orchestration can also be adapted to a Linux host using Bash. Windows-specific WSL and USB attachment steps would need Linux equivalents. The optimized native-Linux orchestrator is not implemented here.
## Architecture and processing time

See the [process and call diagram](PROCESS-FLOW.txt) for the Windows, WSL and live-robot paths.

Windows launchers and operator documentation are in the repository root. Linux scripts, helpers, and fixtures are under `wsl/` and can be run from the repository root with commands such as `bash wsl/build-pib-image.sh`. Windows handles USB reader selection and attachment. WSL2 runs the Linux image tools. This keeps the device workflow integrated with Windows while using Linux filesystem, snapshot, cleanup, and shrinking tools. For routine builds, the workspace uses an ext4 filesystem on the external SSD; compressed images and the Imager catalog are saved on a Windows-accessible drive.

The pipeline reads the source card as a read-only input and applies sanitation to a copy-on-write device-mapper snapshot, so the original card and saved raw capture remain unchanged. It uses PiShrink to reduce the filesystems and image, then streams the prepared image through Zstandard compression. Hashes are calculated during capture and output streaming, avoiding separate full-image reads for those hashes. Optional archive verification reads the compressed file back. Seekable Zstandard is an optional parallel encoder mode with independent frames; the standard compressed output remains a regular Zstandard stream.

These choices reduce extra disk traffic and let compression use available CPU cores while preserving a recoverable raw capture. The card is read in one sequential capture pass; later processing works from the saved capture and snapshot. Details and tradeoffs are in [workspace and storage](WORKSPACE.md) and [seekable Zstandard](SEEKABLE_ZSTD.md).

## Write a template with Raspberry Pi Imager

Install Raspberry Pi Imager from the [official Raspberry Pi software page](https://www.raspberrypi.com/software/). After a successful build, open the compressed-output folder in Windows Explorer and double-click `pib-images.rpi-imager-manifest`. Raspberry Pi Imager opens the catalog; select the PIB template and the SD card to write. Use the Imager customization steps to set the network, hostname, locale, and other first-boot options. Network settings are applied automatically during first boot.

The individual image entry is also available as `NAME.rpi-imager-manifest`. Use the shared catalog when it contains multiple builds. For the complete Imager workflow, including account settings for an already-prepared PIB image, see [build and operator workflow](OPERATIONS.md).

## Requirements and first-time setup

The pipeline needs Windows 11 with WSL2 (Ubuntu or Debian), `usbipd-win`, the Linux build tools, a kernel with the `dm-snapshot` target, PiShrink, and an SD-card reader. The launcher selects a distro using files and tools; Bash checks the kernel target before capture. An external SSD is recommended for the Linux workspace. Follow [WSL and pipeline setup](SETUP.md) for prerequisites and installation. For a new workstation, we recommend asking the agent to check system readiness and complete the initial setup using that guide; see [agent instructions](AGENTS.md).

Use the external SSD for routine runs when available. For a command prompt entry point that works from any current directory and accepts the launcher's usual arguments, run `start-pib-image-build.cmd` in this directory. It displays the final success or failure result and waits for a key before closing, so the outcome remains visible. The primary desktop shortcut can also target `start-pib-image-build.ps1` with `-NoExit` so the PowerShell window remains open after the run. By default, the launcher shows pipeline stages, utility progress, and errors; add `-Verbose` to the Windows launcher (or `--verbose` to direct Bash runs) to include detailed launcher, pipeline, and sanitation messages.

## Guides

- [Set up WSL and install pipeline dependencies](SETUP.md).
- [Choose storage, inspect outputs, and manage workspace files](WORKSPACE.md).
- [Understand offline and compact sanitation](SANITATION.md).
- [Run the build, use Imager, verify first boot, and recover interrupted work](OPERATIONS.md).
- [Run pipeline checks and review maintenance notes](DEVELOPMENT.md).
- [Create and inspect seekable Zstandard images](SEEKABLE_ZSTD.md).
- [Review the experimental compact template mode](EXPERIMENTAL.md).

For agent guidance, see [pipeline-specific instructions](AGENTS.md), the [image-template preparation skill](.agents/skills/pib-image-template-preparation/SKILL.md), and the [Linux system-readiness skill](.agents/skills/pib-linux-system-readiness/SKILL.md).
