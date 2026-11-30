# PIB image pipeline agent instructions

Use these instructions when checking, setting up, or operating the image pipeline from this directory.

## First-time setup

- Read [the setup guide](SETUP.md) before installing dependencies. Use the [Linux system-readiness skill](.agents/skills/pib-linux-system-readiness/SKILL.md) to inspect Windows, WSL2, the Linux distribution, virtualization, mounts, and available storage before changing anything.
- Reuse components that are already installed and working. Do not reinstall WSL, a distribution, `usbipd-win`, or Linux packages without first checking their state.
- Follow the pinned PiShrink version and package commands in `SETUP.md`. Install `t2sz` only when the user wants seekable Zstandard output.
- Prefer the external SSD for source captures, snapshot work, and build reports when it is available. Confirm the chosen workspace and output paths. During workstation setup, create or configure the primary desktop shortcut for those paths, inspect an existing shortcut before changing it, and verify the saved target and arguments. Do not silently fall back to local WSL storage when the user requested the SSD.
- If the configured SSD or VHDX is unavailable, tell the user and offer to reconnect it or use local WSL storage for this run, unless the user has already chosen. A VHDX that is accessible in Windows but not mounted in WSL can be attached by the launcher. The local default workspace is `/var/lib/pib-image-work`, with `captures/`, `prepared/`, and `work/` below it. If the user chooses local storage, check the required free-space budget from [workspace and storage](WORKSPACE.md), preserve the external-SSD shortcut, and let the launcher perform its local-storage confirmation.
- After setup, check the distro runs as WSL2, verify required executables against the dependency list and script preflight checks without starting a build, confirm the supported PiShrink version, and verify the selected workspace resolves to the intended filesystem. Report what is ready and any remaining operator action.

## Safety and authorization

- Setup does not authorize capturing or modifying a card. Do not start the image pipeline unless the user asks for a build or reprocessing run.
- Never guess a USB bus ID, `/dev/sdX`, drive letter, VHDX path, or workspace mount. Identify the current device and storage from live output.
- Do not change BIOS/UEFI settings, global PowerShell execution policy, or reboot Windows automatically. Use visible Administrator PowerShell only for operations that require Windows elevation, and verify the command's exit code.
- Keep credentials out of commands, scripts, and logs. Do not run cleanup against the source card; image sanitation is performed on the pipeline's working snapshot.

## Operating a build

For source selection, workspace choice, build options, Imager writing, and recovery, follow [the operator workflow](OPERATIONS.md), [workspace guidance](WORKSPACE.md), and [sanitation modes](SANITATION.md). Use the [image-template preparation skill](.agents/skills/pib-image-template-preparation/SKILL.md) for agent-side orchestration. Treat the guides and current scripts as the source of truth; do not duplicate their full procedures here.

For filesystem I/O errors, an ext4 journal abort, or `emergency_ro` on the external workspace VHDX, use the [workspace recovery skill](.agents/skills/pib-workspace-recovery/SKILL.md); do not repair during routine readiness checks or image builds.

Use the existing shortcut or launcher for routine builds. Create or change the shortcut during workstation setup, troubleshooting, reconfiguration, or when the user asks; do not change it merely because a build is requested.

## Connecting the external workspace without a build

- If the user asks to connect or mount the external workspace as a standalone action, run `.\mount-pib-workspace.ps1` from the repository root. It attaches the configured VHDX if needed, mounts it read-write, and verifies the filesystem UUID, mount mode, and workspace directory. It selects the same suitable WSL distribution as the build launcher (or prompts when ambiguous). Defaults for the disk and workspace are `D:\PIB-ImageBuild\pib-workspace.vhdx` and `/mnt/pib-storage/pib-work`; use `-Distro`, `-WorkspaceVhdxPath`, or `-WorkspaceDirectory` when the user selected different values.
- This command does not start a build, format the disk, or attempt filesystem repair. If attachment requires elevation, it opens a visible Administrator PowerShell and checks its exit code.
- If the filesystem is already mounted read-only, or mounting reports I/O/filesystem errors, stop and report the observed error. Do not force a remount or run repair automatically.
- `start-pib-image-build.ps1` still connects the external workspace for normal builds. Both entry points use `pib-workspace.ps1` for attachment and mount validation.
