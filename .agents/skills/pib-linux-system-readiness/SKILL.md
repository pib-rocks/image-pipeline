---
name: pib-linux-system-readiness
description: Use when checking or configuring the local Linux or WSL2 environment used for PIB image work, especially when WSL, Ubuntu, virtualization, mounts, storage, or required tools are unavailable.
---

# PIB Linux System Readiness

Use this skill for the local Linux environment that runs PIB image tooling, including Ubuntu on WSL2. Remote Raspberry Pi operations are outside the scope of this image-pipeline repository.

## Establish the current state

Start with read-only checks. Identify which layer is failing before changing settings.

On Windows, for WSL image work, inspect:

~~~powershell
wsl.exe --status
wsl.exe --list --verbose
Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Windows-Subsystem-Linux
Get-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform
Get-CimInstance Win32_Processor | Select-Object Name,VirtualizationFirmwareEnabled,VMMonitorModeExtensions,SecondLevelAddressTranslationExtensions
~~~

Run the optional-feature and firmware queries from Administrator PowerShell if an ordinary session reports an elevation error. Check the WSL engine, the registered distro, its WSL version, both Windows optional features, and firmware virtualization separately. A WSL status message can identify missing features or firmware virtualization, but it does not prove a distro is installed or that it starts successfully.

Select the distro the pipeline will actually use before checking Linux state. From the repository root, run:

~~~powershell
. .\pib-wsl-distro.ps1
$wsl = (Get-Command wsl.exe).Source
$distros = @(Get-PibInstalledWslDistros -WslPath $wsl)
if ($distros.Count -eq 0) { throw 'No WSL distributions are installed.' }
$distro = Select-PibWslDistro -Installed $distros -WslPath $wsl -RepositoryPath $PWD.Path
~~~

Pass `-Requested $Distro` to the selector when the user chose `-Distro`. This applies the launcher's prepared-distro selection and prompts if it is ambiguous. Do not use the WSL default distro as a substitute: mounts are per distro, so an external workspace mounted in one distro may be absent from another.

Inside that selected Linux distro, record:

~~~sh
hostnamectl
cat /etc/os-release
uname -a
uptime
timedatectl status
systemctl is-system-running
systemctl --failed --no-legend
lsblk -f
findmnt
df -hT
free -h
swapon --show
~~~

### Verify kernel capabilities for image snapshots

A working WSL2 distro and an installed `dmsetup` do not establish snapshot support. In the selected distro, as root, check:

~~~sh
uname -r
zcat /proc/config.gz | grep -E '^(CONFIG_DM_SNAPSHOT=|# CONFIG_DM_SNAPSHOT is not set)' || true
modprobe dm-snapshot || true
dmsetup targets
~~~

Require a `snapshot` target in the last output. A built-in target also works even if modprobe fails. If the target is absent, mark image builds unready before capture. Inspect the active kernel and the Windows `.wslconfig` kernel/kernelModules overrides. A custom USB kernel can omit snapshot support. Prefer the standard WSL kernel when it meets the operator's USB requirements; verify the target after any authorized restart. Do not edit global WSL settings or run `wsl --shutdown` without operator authorization. Shutdown affects all running WSL distributions. Preserve the previous configuration for rollback. Verify the actual SD reader separately when available.

Treat `systemctl` as a status probe, not a single pass/fail gate. A newly started WSL distro can report `starting`; check again after startup settles. `degraded`, `offline`, or a nonzero `systemctl` exit needs investigation, but judge capture readiness from the required pipeline commands, device access, and workspace checks too. A diagnostic service-state result alone does not establish that image capture will fail.

For a PIB image workspace requested on a removable SSD, check the configured Windows volume and VHDX file first. Distinguish a disconnected or inaccessible SSD/VHDX from an accessible VHDX that is merely not attached or mounted in WSL. For a readiness-only mount check, run `.\mount-pib-workspace.ps1` from the repository root; it attaches the configured VHDX if needed, mounts read-write, and verifies the ext4 type, `pib-storage` label, UUID, and workspace directory. It may require visible Administrator PowerShell. For a build, the launcher attaches the VHDX only when the external workspace is explicitly selected with `-WorkspaceDirectory /mnt/pib-storage/pib-work`; with no workspace option it uses an already mounted `/mnt/pib-storage/pib-work`, otherwise it chooses `/var/lib/pib-image-work` and asks for local-storage confirmation. After attachment, verify that `findmnt -T /mnt/pib-storage/pib-work` resolves to the expected filesystem and that mount options include `rw`; `df` alone does not prove the mount source or mode. If an explicitly requested external path resolves to `/` or another local WSL filesystem, stop before writing image data; do not silently switch storage. If the SSD or VHDX is unavailable, report the precise finding to the caller so the workspace choice can be made. When local WSL storage is intentionally selected instead, inspect the actual chosen workspace path and its filesystem, check both WSL free space and physical free space on the Windows volume backing its VHDX, and let the pipeline ask for local-storage confirmation. Use the capacity guidance in [workspace and storage](../../../WORKSPACE.md).

If the workspace reports `emergency_ro`, ext4 journal aborts, or persistent filesystem I/O errors and the user requests repair, stop normal readiness/mount attempts and follow the [PIB workspace recovery skill](../pib-workspace-recovery/SKILL.md); never repair during readiness checks.

## Configure WSL and Linux

- Change only settings needed for the user's requested task. Inspect the current value first, make a narrow change, then verify the resulting state.
- Install WSL or a distro only when the user has requested setup or authorized it. For the PIB image workflow, use Ubuntu or Debian on WSL2 as described in [README.md](../../../README.md). Install Ubuntu with wsl.exe --install --distribution Ubuntu, then complete its first-launch account prompts interactively and verify version 2 with wsl.exe --list --verbose.
- If WSL reports that Microsoft-Windows-Subsystem-Linux or VirtualMachinePlatform is disabled, enable each missing feature from Administrator PowerShell with NoRestart, then check RestartNeeded:
~~~powershell
Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Windows-Subsystem-Linux -All -NoRestart
Enable-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform -All -NoRestart
~~~
Never restart Windows automatically. If Windows reports that a restart is required, stop and let the user choose when to restart; recheck WSL afterward.
- If WSL2 reports firmware virtualization is disabled, distinguish that from Windows feature state. Do not change BIOS/UEFI settings; tell the user which firmware setting needs attention.
- Do not change PowerShell's execution policy globally to run diagnostics. Prefer direct commands or a correctly quoted, single EncodedCommand when launching an operator-visible elevated PowerShell. A flattened Start-Process -ArgumentList can lose nested quoting. Never automate UAC. Inspect the existing attempt's output and exit code; a process ID is not proof of completion. If the operator must interact and visibility is uncertain, ask them to check the existing window before launching another.
- If Wsl/E_ACCESSDENIED occurs, retry the same authorized check through the approved elevated path. For VHDX attachment, follow the visible Administrator PowerShell procedure in the image-template preparation skill; do not loop ordinary retries.
- Identify Linux block devices by filesystem UUID, label, model, capacity, and partition layout. Never guess /dev/sdX or mount a device based on a prior session. For the Windows image-build launcher with a workspace under /mnt/pib-storage, let the launcher check/attach the workspace VHDX after USB reader attachment, then mount by the unique pib-storage ext4 UUID and verify the requested path with findmnt. For direct Bash work, manually attach the VHDX from Administrator PowerShell, then mount its filesystem by UUID. A WSL fstab entry mounts an already attached filesystem; it does not attach the VHDX. WSL shutdown and Windows restart may require a fresh VHDX attach.
- Keep Linux credentials out of command lines and logs. Use interactive prompts for passwords; do not run sudo commands non-interactively when they may wait for input.

## Report readiness

State the observed OS/distro, WSL version, feature and virtualization status, mount source, and relevant free space. Separate confirmed findings from likely causes. If a change needs elevation, a restart, or firmware work, report the exact remaining step and do not claim the environment is ready until the relevant checks pass.
