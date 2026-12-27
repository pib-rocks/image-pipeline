#!/usr/bin/env bash
set -Eeuo pipefail
image="${1:?Expected captured image}"
[[ -f "$image" && ! -L "$image" ]] || { echo 'Expected a regular image file.' >&2; exit 1; }
(( EUID == 0 )) || { echo 'Run as root.' >&2; exit 1; }
loop=""
mount_dir=""
zero_file=""
error_file=""
finish() {
  local status=$?
  if [[ -n "$zero_file" ]]; then rm -f -- "$zero_file" || status=1; fi
  if [[ -n "$mount_dir" ]] && mountpoint -q "$mount_dir"; then umount -- "$mount_dir" || status=1; fi
  if [[ -n "$loop" ]]; then losetup -d -- "$loop" || status=1; fi
  if [[ -n "$mount_dir" ]]; then rmdir -- "$mount_dir" || status=1; fi
  if [[ -n "$error_file" ]]; then rm -f -- "$error_file" || status=1; fi
  exit "$status"
}
trap finish EXIT
loop="$(losetup --find --show --partscan -- "$image")"
udevadm settle
mapfile -t partitions < <(lsblk -nrpo NAME,FSTYPE -- "$loop" | awk '$2 == "vfat" {print $1}')
[[ ${#partitions[@]} == 1 ]] || { echo 'Expected exactly one FAT partition.' >&2; exit 1; }
mount_dir="$(mktemp -d "$(dirname -- "$image")/.boot-mount.XXXXXX")"
error_file="$(mktemp "$(dirname -- "$image")/.fat-error.XXXXXX")"
mount -t vfat -o nosuid,nodev,noexec -- "${partitions[0]}" "$mount_dir"
[[ -f "$mount_dir/cmdline.txt" && -f "$mount_dir/config.txt" ]] || { echo 'Expected Raspberry Pi boot partition.' >&2; exit 1; }
for name in user-data meta-data network-config vendor-data firstrun.sh pib-setup .pib-firstboot-pending .pib-firstboot-consumed; do
  [[ ! -e "$mount_dir/$name" && ! -L "$mount_dir/$name" ]] || { echo "Boot residue remains: $name; prepare the robot again." >&2; exit 1; }
done
for ((index=0; index<1024; index++)); do
  candidate="$mount_dir/.pib-zero-${BASHPID}-${RANDOM}"
  [[ ! -e "$candidate" ]] || { echo 'Temporary file collision.' >&2; exit 1; }
  zero_file="$candidate"
  if LC_ALL=C dd if=/dev/zero of="$zero_file" bs=4M status=none conv=fsync 2>"$error_file"; then
    continue
  fi
  if grep -qi 'No space left on device' "$error_file"; then
    [[ "$(stat -f -c %f -- "$mount_dir")" == 0 ]] || { echo 'Backing storage ran out before FAT was full.' >&2; exit 1; }
    break
  fi
  if grep -qi 'File too large' "$error_file"; then continue; fi
  cat "$error_file" >&2
  exit 1
done
(( index < 1024 )) || { echo 'FAT zero-fill limit exceeded.' >&2; exit 1; }
sync -f "$mount_dir"
for path in "$mount_dir"/.pib-zero-"${BASHPID}"-*; do
  [[ -f "$path" ]] || continue
  rm -f -- "$path"
done
zero_file=""
sync -f "$mount_dir"
