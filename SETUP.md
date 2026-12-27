# WSL and pipeline setup

## Prerequisites

Use Windows 11 with WSL2 and an Ubuntu or Debian distribution. If WSL is new to this PC, install Ubuntu from an administrator PowerShell and restart Windows if prompted.

```powershell
wsl --install -d Ubuntu
```

Open Ubuntu from the Start menu and complete the first launch prompts for a Linux username and password. Use this password when Linux `sudo` prompts for it. In PowerShell, update WSL and check the distribution name and version. Use that exact name for the launcher's `-Distro` option if needed. [Microsoft WSL setup](https://learn.microsoft.com/windows/wsl/install)

```powershell
wsl --update
wsl --list --verbose
```

The selected distribution must show version `2`. Install `usbipd-win` from Windows PowerShell, then open a fresh terminal if needed to pick up its PATH entry. Use `usbipd` to share the USB reader with WSL. [Microsoft USB sharing instructions](https://learn.microsoft.com/windows/wsl/connect-usb)

```powershell
winget install --interactive --exact dorssel.usbipd-win
usbipd --version
```

In the selected Linux distribution, install the build dependencies.

```sh
sudo apt update
sudo apt install coreutils curl dmsetup e2fsprogs file findutils kmod mount parted pigz psmisc python3 udev util-linux zstd
```

`psmisc` provides `fuser`, used by the image-deletion helper to check whether files are open.

Seekable output is optional and requires `t2sz` in the selected WSL distribution. Install its Debian package from the [official releases](https://github.com/martinellimarco/t2sz/releases); ordinary builds do not need it. Use Raspberry Pi Imager 2.0.12 or newer for multi-frame Zstandard images.

See [Seekable Zstandard for PIB images](SEEKABLE_ZSTD.md) for the feature rationale and reader-stack status.

Before capture, verify the selected distro's kernel supports device-mapper snapshots. From an elevated Linux shell in that distro, run `uname -r`, `modprobe dm-snapshot || true`, and `dmsetup targets`. The output must include `snapshot`; a built-in target may be present even if modprobe fails. A custom kernel configured in Windows `.wslconfig` can lack this target even when WSL2 and `dmsetup` are installed. Prefer the standard WSL kernel if it supports your USB devices. Changing the kernel requires a WSL restart, which stops all distributions; save work and preserve the previous configuration first. Verify the SD reader separately.

Install PiShrink v26.03.16 where `sudo` can find it, or pass its executable path with `--pishrink` when building manually. The snapshot adapter checks this version and required script patterns, and rejects unsupported versions. It uses PiShrink with `-n` to skip its update check and leaves first-boot root expansion enabled. The WSL kernel must support `dm-snapshot`. [PiShrink installation instructions](https://github.com/Drewsif/PiShrink#installation)

```sh
pishrink_download="$(mktemp)"
curl --fail --location https://raw.githubusercontent.com/Drewsif/PiShrink/v26.03.16/pishrink.sh \
  --output "$pishrink_download" &&
  sudo install -m 0755 "$pishrink_download" /usr/local/bin/pishrink.sh
rm -- "$pishrink_download"
sudo test -x /usr/local/bin/pishrink.sh
```

Keep the repository available inside WSL (for example under `/mnt/c/Users/.../PIB` or inside the WSL filesystem). The mutable copy-on-write snapshot and physical capture must be on one persistent WSL Linux filesystem; the compressed image can be placed on another filesystem. Local workspace files default to `/var/lib/pib-image-work/{captures,prepared,work}`. Use `-WorkspaceDirectory` to put them under a different Linux mount. Microsoft recommends keeping Linux-tool working files in the WSL Linux filesystem for performance. See Microsoft's [WSL filesystem performance guidance](https://learn.microsoft.com/en-us/windows/wsl/interop).

## Optional external SSD workspace

The pipeline can use a VHDX containing an ext4 filesystem labelled `pib-storage`. The Windows launcher expects the default file at `D:\PIB-ImageBuild\pib-workspace.vhdx`; see [workspace and storage](WORKSPACE.md) for mount behavior and space requirements. This repository does not include a VHDX creation script.

To attach and mount an existing workspace without starting a build, run `.\mount-pib-workspace.ps1` from the repository root. It selects the same suitable WSL distribution as the build launcher (or prompts when ambiguous), and defaults to the VHDX path above and `/mnt/pib-storage/pib-work`. Override these with `-Distro`, `-WorkspaceVhdxPath`, and `-WorkspaceDirectory` as needed. The script mounts read-write and verifies the selected filesystem and workspace directory.

For a new workspace, create a dynamically expanding VHDX on the external SSD with Windows Disk Management (**Action → Create VHD**). Set its virtual capacity to cover the Linux workspace estimate with margin; for a 64 GB card, plan for about 121 GiB plus margin. This covers the full source capture and the preflight worst-case sparse snapshot overlay. The Windows launcher normally stores the compressed image separately in Downloads; if that output is on the same physical SSD as the VHDX, also allow about 61 GiB plus margin of host free space for it. The VHDX virtual capacity itself does not need to include that separate output. Do not create or format a Windows volume inside the VHDX. Detach the blank VHDX from Windows Disk Management. Before attaching it to WSL, record the current disks with `lsblk --bytes --paths -o NAME,TYPE,SIZE,MODEL,FSTYPE,LABEL`. Then attach it from Administrator PowerShell:

```powershell
wsl --mount --vhd "D:\PIB-ImageBuild\pib-workspace.vhdx" --bare
```

After attachment, run the same `lsblk` command and compare the output. Identify the newly attached blank VHDX by its capacity and device details; never select the physical SSD, SD card, or another existing disk. Only after confirming the target is the newly created blank VHDX, create its ext4 filesystem and label:

```sh
sudo mkfs.ext4 -L pib-storage /dev/sdX
sudo blkid -t LABEL=pib-storage -o device
```

Replace `/dev/sdX` only with the verified new VHDX device. Formatting erases the selected device. Before mounting by label, confirm `sudo blkid -t LABEL=pib-storage -o device` returns only the new VHDX; stop if another filesystem has the same label. Then mount and create the path checked by the Windows launcher:

```sh
sudo mkdir -p /mnt/pib-storage
sudo mount -L pib-storage /mnt/pib-storage
sudo mkdir -p /mnt/pib-storage/pib-work
findmnt --target /mnt/pib-storage
findmnt --target /mnt/pib-storage/pib-work
```

Confirm both `findmnt` commands report the `pib-storage` ext4 filesystem. The workspace directory must exist because the Windows launcher verifies it before starting the Linux build. The launcher can attach and mount this configured VHDX on later builds when `-WorkspaceDirectory /mnt/pib-storage/pib-work` is selected.

## Desktop shortcut

During workstation setup, create a `PIB Image Pipeline` desktop shortcut to the repository's `start-pib-image-build.cmd`, or inspect an existing shortcut before updating it. Set its working directory to the repository root and its arguments to the selected WSL distribution, workspace, and compressed-output paths. For an external workspace use `-WorkspaceDirectory /mnt/pib-storage/pib-work` and set `-WorkspaceVhdxPath` if the VHDX differs from the default. A deliberately local setup can use a local WSL workspace instead. Add `-SeekableZstd` only when wanted and installed, and `-VerifyArchive` only when a compressed-file readback is wanted. Do not hard-code the USB bus ID or Linux device path. Read the shortcut back to verify its target, arguments, and working directory. Creating it does not start a build. Routine runs use the existing shortcut; update it when reconfiguring or troubleshooting the workstation.
