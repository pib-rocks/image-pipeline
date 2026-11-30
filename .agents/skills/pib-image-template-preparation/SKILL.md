---
name: pib-image-template-preparation
description: Use when capturing or reprocessing a configured PIB Raspberry Pi OS image in WSL to sanitize it, shrink it, and prepare it for Raspberry Pi Imager.
---


# PIB image-template preparation

Use the repository WSL2 pipeline as the source of truth. Separate one-time workstation setup from routine image builds: prepare WSL, storage, dependencies, and the launch shortcut when setting up a workstation; for an ordinary build, use the existing launcher and follow the workspace choice below. For storage details, see [workspace and storage](../../../WORKSPACE.md); for first-time setup, see [pipeline setup](../../../SETUP.md).

Use the [PIB Linux System Readiness skill](../pib-linux-system-readiness/SKILL.md) to check WSL2, the selected Ubuntu or Debian distro, virtualization, and the mounted Linux workspace before image work. Use the shared distro selector in `pib-wsl-distro.ps1` or pass the user's explicit `-Distro`; do not assume the WSL default distro is the one used by the pipeline, because mounts are per distro.

**Do not accept access errors as completion.** If any requested WSL command or required local operation fails with `Wsl/E_ACCESSDENIED`, access denied, permission denied, insufficient privilege, or an equivalent error, treat that operation as incomplete. Confirm it is authorized, then retry the same operation using the platform's approved elevated-access mechanism. For ordinary WSL checks, first retry through `exec_command` with `sandbox_permissions: "require_escalated"`; if Windows administrator rights are required, use an operator-visible elevated PowerShell path and verify its exit code. Do not silently skip the check, infer success from an earlier run, or report the task complete while the requested result remains unverified. If elevation is unavailable or denied, report the exact command, attempts, whether anything changed, and the concrete blocker; resume when the blocker is cleared.

**Verify terminal and UAC state.** A `Start-Process` PID does not prove visibility, UAC approval, or completion. Inspect the existing process and output; when the operator must interact and prompt visibility is uncertain, ask them to check that window before starting a duplicate. Verify the exit status and resulting mount, USB attachment, file, or report.

## One-time workstation setup

Before the first build, use [Linux system readiness](../pib-linux-system-readiness/SKILL.md), [pipeline setup](../../../SETUP.md), and [first-time checks](../../../AGENTS.md). Verify WSL2, the selected distro, repository path, dependencies, pinned PiShrink version, and chosen workspace; install optional `t2sz` only when wanted. First-launch account creation is interactive. Do not reboot automatically, expose passwords, or start a build as a readiness check.

When asked to assess an already configured workstation's readiness, inspect its primary desktop shortcut too. Read back the shortcut target, arguments, and working directory; confirm the target exists and the arguments select the intended distro, workspace, and compressed-output directory. Report a stale or broken shortcut as a readiness issue. Change it only as part of workstation setup, troubleshooting, reconfiguration, or when the user asks.

During workstation setup, create a `PIB Image Pipeline` desktop shortcut if absent, or inspect the existing shortcut before updating it. Point it to the repository's `start-pib-image-build.cmd`, set the working directory to the repository root, and configure the selected distribution and storage paths. For an external workspace, pass `-WorkspaceDirectory /mnt/pib-storage/pib-work` and the chosen Windows compressed-output directory; use `-WorkspaceVhdxPath` when the VHDX is elsewhere than the launcher default. For a deliberately local setup, use the selected local workspace and output paths. Add `-SeekableZstd` only when desired and available, and `-VerifyArchive` only when a full readback is wanted. Do not hard-code a USB bus ID or `/dev/sdX`. Read the saved shortcut back and verify its target, arguments, and working directory. Creating or checking it does not start a build. Preserve an existing external-SSD shortcut when the SSD is temporarily unavailable; use a separate one-time command for a local run.

## Routine image builds

Use the existing shortcut or launcher for routine builds. Do not create or reconfigure a shortcut as a routine build step; inspect or change it when troubleshooting, reconfiguring the workstation, or explicitly requested by the user.

### Choose the workspace

Prefer the external SSD when available. For a configured removable SSD, first check in Windows that the volume and VHDX file are accessible. A missing WSL mount alone does not mean the SSD is disconnected. For a readiness-only mount, run `.\mount-pib-workspace.ps1`; it attaches and mounts the external workspace without starting a build. For a build that should use the external workspace, explicitly pass `-WorkspaceDirectory /mnt/pib-storage/pib-work`; the launcher then attaches the configured VHDX if needed and verifies the mount. With no workspace option, the launcher uses the external workspace only if it is already mounted; otherwise it selects `/var/lib/pib-image-work` and asks for local-storage confirmation. Verify the external mount is ext4 labelled `pib-storage`, has the expected UUID, and includes `rw` in its mount options. If the SSD or VHDX is unavailable, tell the user what is missing and offer to reconnect it or use local WSL storage for this build; honor a choice already made. For reconnection, wait and repeat the checks. For an intentionally local run, check WSL and physical Windows free space, use a separate local-workspace command, and preserve the external-SSD shortcut. Never silently switch a requested external workspace to local storage. See [workspace guidance](../../../WORKSPACE.md) for paths, capacity, and automatic selection when no workspace is specified.

Review any visible Administrator window and its exit code; never automate UAC. If the launcher cannot open Administrator PowerShell, stop and give the operator `wsl.exe --mount --vhd "<configured VHDX path>" --bare` with the actual selected path substituted; resume after they report the exit code. A normal shell retry or a sandbox-only retry does not grant Windows administrator rights. For direct Bash runs, follow [pipeline setup](../../../SETUP.md); direct Bash does not attach the VHDX automatically. During readiness checks, `systemctl is-system-running` may briefly report `starting` just after WSL starts; check it again after startup settles and assess required pipeline commands and mounts separately.

Move only completed inactive artifacts. The deletion helper can offer interrupted `.part` captures; inspect their recovery value and get the operator's confirmation before deletion. See the workspace guide for the deletion and resume helpers.

Routine runs show pipeline stages, external-tool progress, and errors. Use `-Verbose` with the Windows launcher or `--verbose` with direct Bash when detailed launcher, pipeline, and sanitation messages are needed for diagnosis.

## Workflow

1. **Check storage capacity.** WSL free-space figures are virtual; confirm physical host space using [workspace and storage](../../../WORKSPACE.md). The launcher has no capture-only mode; when explicitly requested, use the [manual capture procedure](../../../OPERATIONS.md#capture-a-card-without-processing) only when a full capture fits.

   The pipeline writes a physical capture to `.part`, verifies its byte count, promotes it to `.img`, then writes the capture report. The resume helper can finish report creation if finalization was interrupted. Never pass a `.part` file to `-SourceImage`; do not delete earlier raw captures to reclaim space without approval.

   **Resume an interrupted physical capture instead of rereading its prefix.** The current resume helper requires the external `pib-storage` filesystem and the same physical card; local WSL captures are not supported. Preserve `.img.part`, ensure card partitions are unmounted, and follow the [canonical resume procedure](../../../OPERATIONS.md#resume-an-interrupted-physical-card-capture).
2. **Choose the input.** Use the documented Windows launcher defaults or `-SourceImage` for an existing raw capture. Verify the selected card identity before reading; the launcher filters physical cards to Raspberry Pi boot files plus a supported PIB hardware marker on the ext4 root, and prints the full size and detected variant. It mounts root partitions read-only with journal replay disabled. For exact selection and reprocessing behavior, see [the operator workflow](../../../OPERATIONS.md).
3. **Protect the source.** The selected SD card and saved raw capture are read-only inputs. The pipeline sanitizes and shrinks a copy-on-write snapshot of the read-only source, then streams it through compression. It streams the reduced snapshot directly to `.img.zst` without retaining a second raw `.img`; decompress the archive when a raw image is needed. Do not run filesystem repair, cleanup, or shrink commands against the source device or original capture.
4. **Choose sanitation mode.** The pipeline defaults to offline mode; `-CompactTemplate` (`--compact-template`) selects experimental compact mode. Follow [sanitation guidance](../../../SANITATION.md) for retained data, recovery prerequisites, and data-loss scope; cleanup is not a scan for arbitrary secrets. Verify first boot on a separate card before distribution.
5. **Shrink and compress in WSL.** Use `-Comment TEXT` (`--comment TEXT`) to set the optional manifest comment in advance, or `-SkipComment` (`--skip-comment`) to suppress its prompt; never include secrets. Prefer `-SeekableZstd` (`--seekable-zstd`) for template output when `t2sz` is installed; use `-VerifyArchive` (`--verify-archive`) only when a full compressed-file readback is wanted. Follow [setup](../../../SETUP.md) for dependencies and [seekable Zstandard guidance](../../../SEEKABLE_ZSTD.md) for format details. Keep workspace and output on the intended filesystems; see [workspace guidance](../../../WORKSPACE.md).
6. **Write with Imager.** Use Raspberry Pi Imager 2.x and open the generated shared manifest from Windows Explorer. For account, network, and customization details, follow [the Imager workflow](../../../OPERATIONS.md#open-the-image-in-raspberry-pi-imager). If Imager rejects a WSL UNC image path, set `-CompressedOutputDirectory` to a Windows-local path and load the generated manifest through Imager Content Repository.
7. **Verify before distribution.** Write to a separate test card and complete the [first-boot verification](../../../OPERATIONS.md#first-boot-verification). Check autologin, container networking, and veth notifications; template cleanup comments out `userconf-pi/autologin` because Imager customization may replace an existing account, and adds a NetworkManager `veth*` unmanaged rule. A generated manifest or completed build does not itself prove those behaviors or first-boot success. For `cc_netplan_nm_patch`, consult the PIB robot operations guidance maintained in the PIB setup workspace.

## Inspect a freshly written SD card without changing it

For an explicitly requested cleanup dry-run, follow [read-only card inspection](../../../OPERATIONS.md#inspect-a-freshly-written-card-read-only): independently verify the reader and device, mount the identified root read-only with journal replay disabled, and cleanly unmount and detach it afterward. Never run `--apply`, filesystem repair, or PiShrink on the physical card.

## Inspect a compressed image

For random-access inspection, follow [seekable-image inspection](../../../SEEKABLE_ZSTD.md#inspect-a-seekable-image). Use read-only loop and filesystem mounts (`ro,noload` for ext4). A single-frame `.zst` does not provide efficient random reads. If `ratarmount` fails, diagnose the error before choosing another reader.

## Stop conditions

- The source device, image path, or capacity is ambiguous.
- A requested external workspace is unavailable: follow [Choose the workspace](#choose-the-workspace) before proceeding.
- The available physical space on the volume backing the WSL workspace or on the compressed-output drive is below its planned peak, even if WSL reports ample virtual free space.
- A capture is interrupted or its byte count/hash is not verified. Keep it marked as partial and never process it as a source image. Remove only partial files whose paths and run identifier have been confirmed; preserve earlier raw captures.
- The input does not match the expected Raspberry Pi OS/PIB layout or has an unknown hardware variant.
- Cleanup, unmount, loop detach, PiShrink, hashing, filesystem measurement, or publishing the prepared WSL image fails.
- A proposed Docker deletion would remove current containers, shared image layers, or data whose persistence has not been established.

## Completion record

After the run, inspect the build report and establish the actual result. If performance is relevant, use stage timings and process or file-progress evidence to distinguish slow work from a stall and identify likely bottlenecks.

When requested or when the run reveals a concrete relevant issue, propose specific improvements to the scripts or this skill; distinguish proposals from implemented changes.

Report the source, relevant output paths and sizes, verification status, and any material failures or limitations. Include hashes, filesystem usage and stage timings when requested or relevant. Filesystem `used` includes metadata; `free` is size minus used; `available` is `df`'s non-root availability and excludes ext4-reserved blocks. Distinguish these from raw/compressed file sizes, and distinguish a completed build from an image that passed first-boot validation.
