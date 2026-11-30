#!/usr/bin/env python3
"""Find disks with Raspberry Pi boot files and a supported PIB root marker.

Candidate FAT and ext4 partitions are mounted read-only in temporary
directories, which are removed during normal exit and handled exceptions.
"""

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
from contextlib import contextmanager
from pathlib import Path
from typing import List, Tuple


MIN_BYTES = 31_000_000_000
MAX_BYTES = 65_000_000_000
PIB_VARIANTS = {"pib4edu", "pib4advanced", "pib5edu", "pib5advanced", "pib5museum"}


class ScanCleanupError(RuntimeError):
    """A temporary read-only partition mount could not be safely released."""


def command(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(args, check=True, capture_output=True, text=True)


def command_diagnostic(error: subprocess.CalledProcessError) -> str:
    detail = (error.stderr or error.stdout or "").strip()
    return f"{error}; {detail}" if detail else str(error)


@contextmanager
def read_only_mount(partition: dict, filesystem: str, options: str):
    path = partition.get("path") or f"/dev/{partition['name']}"
    mount_dir = tempfile.mkdtemp(prefix=f"pib-pi-{filesystem}-")
    mounted = False
    try:
        command("mount", "-t", filesystem, "-o", options, path, mount_dir)
        mounted = True
        actual_options = command("findmnt", "-nro", "OPTIONS", "--target", mount_dir).stdout.strip()
        if "ro" not in actual_options.split(","):
            raise RuntimeError(f"{filesystem} partition did not mount read-only: {path}")
        yield Path(mount_dir)
    finally:
        unmount_error = None
        if mounted:
            try:
                command("umount", "--", mount_dir)
            except subprocess.CalledProcessError as error:
                unmount_error = ScanCleanupError(
                    f"could not unmount temporary {filesystem} mount {mount_dir}: {command_diagnostic(error)}"
                )
        try:
            os.rmdir(mount_dir)
        except OSError as error:
            if unmount_error is None:
                unmount_error = ScanCleanupError(
                    f"could not remove temporary {filesystem} mount directory {mount_dir}: {error}"
                )
        if unmount_error:
            raise unmount_error


def node_is_mounted(node: dict) -> bool:
    if any(point for point in (node.get("mountpoints") or [])):
        return True
    return any(node_is_mounted(child) for child in node.get("children") or [])


def is_pi_boot_partition(partition: dict) -> Tuple[bool, List[str]]:
    path = partition.get("path") or f"/dev/{partition['name']}"
    if not path.startswith("/dev/") or any(c in path for c in "\r\n\t"):
        return False, []

    with read_only_mount(partition, "vfat", "ro,nodev,nosuid,noexec") as root:
        names = {entry.name.lower() for entry in root.iterdir()}
        if "config.txt" not in names or "cmdline.txt" not in names:
            return False, []

        kernel = sorted(name for name in names if name.startswith("kernel") and name.endswith(".img"))
        device_tree = sorted(name for name in names if name.endswith(".dtb"))
        if not kernel or not device_tree:
            return False, []

        cmdline = (root / "cmdline.txt").read_text(encoding="ascii", errors="replace").strip()
        if not cmdline or not any(token.startswith("root=") and token != "root=" for token in cmdline.split()):
            return False, []

        markers = ["config.txt", "cmdline.txt", kernel[0], device_tree[0]]
        overlays_dir = root / "overlays"
        if overlays_dir.is_dir() and any(path.suffix.lower() == ".dtbo" for path in overlays_dir.iterdir()):
            markers.append("overlays/*.dtbo")
        return True, markers


def pib_hardware_variant(partition: dict) -> str:
    path = partition.get("path") or f"/dev/{partition['name']}"
    if not path.startswith("/dev/") or any(c in path for c in "\r\n\t"):
        return ""

    with read_only_mount(partition, "ext4", "ro,noload,nodev,nosuid,noexec") as root:
        marker = root / "etc/pib_hardware_variant"
        if not marker.is_file():
            return ""
        return "".join(marker.read_text(encoding="ascii", errors="replace").split())


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", help="inspect this whole disk instead of auto-discovering USB/removable media")
    args = parser.parse_args()
    requested_device = os.path.realpath(args.device) if args.device else ""
    if requested_device and not requested_device.startswith("/dev/"):
        parser.error("--device must be a Linux block-device path")

    if os.geteuid() != 0:
        print("Run this read-only card scan as root in WSL.", file=sys.stderr)
        return 2
    for utility in ("lsblk", "mount", "umount", "findmnt"):
        if not shutil.which(utility):
            print(f"Required scan utility is missing: {utility}", file=sys.stderr)
            return 2

    try:
        data = json.loads(
            command(
                "lsblk",
                "--json",
                "--bytes",
                "--output",
                "PATH,NAME,TYPE,PARTN,PTTYPE,SIZE,MODEL,SERIAL,TRAN,RM,FSTYPE,MOUNTPOINTS",
            ).stdout
        )
    except (subprocess.CalledProcessError, json.JSONDecodeError) as error:
        detail = command_diagnostic(error) if isinstance(error, subprocess.CalledProcessError) else str(error)
        print(f"Could not inspect WSL block devices: {detail}", file=sys.stderr)
        return 2

    matches = []
    warnings = []
    requested_device_found = False
    for disk in data.get("blockdevices", []):
        disk_path = disk.get("path") or f"/dev/{disk['name']}"
        if disk.get("type") != "disk":
            continue
        try:
            size = int(disk.get("size") or 0)
        except (TypeError, ValueError):
            continue
        if requested_device:
            if os.path.realpath(disk_path) != requested_device:
                continue
            requested_device_found = True
        else:
            if not (MIN_BYTES <= size <= MAX_BYTES):
                continue
            removable = str(disk.get("rm", "")).lower() in ("1", "true")
            if str(disk.get("tran") or "").lower() != "usb" and not removable:
                continue

        if node_is_mounted(disk):
            warnings.append(f"Skipped {disk_path}: the disk or one of its partitions is already mounted.")
            continue

        partitions = disk.get("children") or []
        partition_numbers = [str(partition.get("partn") or "unknown") for partition in partitions]
        if str(disk.get("pttype") or "").lower() != "dos":
            table = disk.get("pttype") or "unrecognized"
            warnings.append(f"Skipped {disk_path}: found partition table {table}; the image pipeline requires MBR/DOS (dos).")
            continue
        if len(partitions) != 2 or set(partition_numbers) != {"1", "2"}:
            numbers = ", ".join(partition_numbers) or "none"
            warnings.append(
                f"Skipped {disk_path}: found {len(partitions)} partition(s) ({numbers}); "
                "the image pipeline requires exactly partitions 1 and 2."
            )
            continue

        boot_partition = next(partition for partition in partitions if str(partition.get("partn")) == "1")
        root_partition = next(partition for partition in partitions if str(partition.get("partn")) == "2")
        boot_type = str(boot_partition.get("fstype") or "unknown").lower()
        root_type = str(root_partition.get("fstype") or "unknown").lower()
        if boot_type != "vfat" or root_type != "ext4":
            warnings.append(
                f"Skipped {disk_path}: expected partition 1 as FAT/vfat and partition 2 as ext4; "
                f"found partition 1={boot_type}, partition 2={root_type}."
            )
            continue

        try:
            matches_boot, boot_markers = is_pi_boot_partition(boot_partition)
        except ScanCleanupError as error:
            print(str(error), file=sys.stderr)
            return 2
        except (subprocess.CalledProcessError, OSError, RuntimeError) as error:
            partition_path = boot_partition.get("path") or f"/dev/{boot_partition['name']}"
            detail = command_diagnostic(error) if isinstance(error, subprocess.CalledProcessError) else str(error)
            warnings.append(f"Could not inspect FAT partition {partition_path}: {detail}")
            continue
        if not matches_boot:
            warnings.append(f"Skipped {disk_path}: partition 1 has no recognized Raspberry Pi boot files.")
            continue

        try:
            variant = pib_hardware_variant(root_partition)
        except ScanCleanupError as error:
            print(str(error), file=sys.stderr)
            return 2
        except (subprocess.CalledProcessError, OSError, RuntimeError) as error:
            partition_path = root_partition.get("path") or f"/dev/{root_partition['name']}"
            detail = command_diagnostic(error) if isinstance(error, subprocess.CalledProcessError) else str(error)
            warnings.append(f"Could not inspect ext4 partition {partition_path}: {detail}")
            continue
        if variant not in PIB_VARIANTS:
            detail = f"unsupported /etc/pib_hardware_variant value: {variant}" if variant else "no /etc/pib_hardware_variant found"
            supported = ", ".join(sorted(PIB_VARIANTS))
            warnings.append(
                f"Skipped {disk_path}: {detail} on partition 2. "
                f"Install a PIB image with one of these variants: {supported}."
            )
            continue

        matches.append(
            {
                "path": disk_path,
                "size": size,
                "model": disk.get("model") or "",
                "serial": disk.get("serial") or "",
                "transport": disk.get("tran") or "",
                "variant": variant,
                "markers": boot_markers,
            }
        )

    if requested_device and not requested_device_found:
        print(f"Could not find whole disk {args.device} in lsblk output.", file=sys.stderr)
        return 2
    if requested_device and not matches:
        warnings.append(f"Selected disk {args.device} is not a supported PIB image candidate.")

    print(json.dumps({"candidates": matches, "warnings": warnings}, ensure_ascii=True, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        print("Card scan interrupted; temporary partition mounts were released.", file=sys.stderr)
        raise SystemExit(130)
