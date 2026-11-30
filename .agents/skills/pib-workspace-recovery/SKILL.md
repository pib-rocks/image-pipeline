---
name: pib-workspace-recovery
description: Use when the external PIB workspace VHDX has ext4 I/O errors, journal aborts, emergency_ro, or will not mount normally and filesystem recovery is requested.
---

# PIB workspace recovery

Use this only for the external workspace VHDX, not for a physical Raspberry Pi card, a source image, or the WSL distro's own virtual disk. Read [workspace and storage](../../../WORKSPACE.md) for the configured workspace and [first-time setup](../../../SETUP.md) for the VHDX layout.

## Entry point

From the repository root, run:

```powershell
.\repair-pib-workspace.ps1
```

Pass `-Distro`, `-WorkspaceVhdxPath`, or `-WorkspaceDirectory` only when the user or current workstation configuration specifies a different value. The script uses the shared WSL distro selector and the repository's visible Administrator PowerShell attach helper. The user must approve the UAC prompt; never automate or bypass it.

The script:

1. Requires the configured VHDX to be accessible, selects the same prepared WSL distro used by the pipeline, and attaches the VHDX bare if it is not already visible in WSL.
2. Identifies the unique ext4 filesystem labelled `pib-storage` by UUID and temporarily disables only its `/etc/fstab` entry, preserving a backup.
3. Runs `wsl --shutdown` to clear mount namespaces, then attaches the VHDX with `wsl --mount --vhd ... --bare`.
4. Resolves the device again by UUID in the same invocation that checks it. It refuses to run `e2fsck` if the filesystem is mounted in any visible mount namespace, or if UUID, type, or label do not match.
5. Runs `e2fsck -f -p`, restores `/etc/fstab`, and mounts/verifies the workspace read-write only for e2fsck exit code 0 or 1.

The block device name (`/dev/sdX`) can change between WSL starts; never cache it. The helper uses UUID and major:minor mount records instead. `-p` allows safe preen repairs without automatically answering yes to every proposed change.

## Stop and recover

- Do not run this automatically as part of a build, ordinary mount, cleanup, or readiness check. A repair requires the user to request recovery.
- Do not remount read-write, run `e2fsck` on a mounted filesystem, use `e2fsck -y`, or operate on a physical source card.
- If multiple filesystems are labelled `pib-storage`, the UUID is ambiguous, any mount remains, I/O errors persist, or `e2fsck` returns 2 or greater, stop without remounting and report the exact diagnostic. Do not retry with a different device path or more aggressive repair flags.
- The script restores `/etc/fstab` after a successful preparation even when attach or repair fails. If restoration itself fails, retain `/etc/fstab.pib-workspace-recovery.bak` and inspect it together with `/etc/fstab` before any further WSL start; do not overwrite either file.
- A successful filesystem check does not establish that the underlying SSD, USB connection, enclosure, or VHDX is healthy. Report recurring host or kernel I/O errors separately. The script does not copy the VHDX or promise recovery from hardware failure.
- After successful repair and mount verification, inspect the previously failing report/artifacts before deciding whether to resume the image build. Do not automatically restart a build.

## Report

Report the selected distro, VHDX path, filesystem UUID, `e2fsck` exit status, whether `/etc/fstab` was restored, and whether the expected workspace path was verified `rw`. Clearly distinguish filesystem repair from diagnosing or fixing the physical storage cause.
