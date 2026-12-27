#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

usage() {
  cat <<'EOF'
Usage: build-pib-image.sh --device /dev/DISK --output-dir NEW_DIRECTORY [--apply]

Run on a separate Linux host after shutting down the prepared robot.
The source disk is read only. Without --apply, show the plan only.
Requires root, PiShrink (PISHRINK or pishrink.sh), dd and zstd.
The output directory must not already exist. Failed runs leave it for inspection.
EOF
}

device=""
output=""
apply=0
while (($#)); do
  case "$1" in
    --device|--output-dir)
      (($# >= 2)) || { usage >&2; exit 2; }
      if [[ "$1" == --device ]]; then device="$2"; else output="$2"; fi
      shift 2 ;;
    --apply) apply=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
[[ -n "$device" && -n "$output" ]] || { usage >&2; exit 2; }
die() { echo "ERROR: $*" >&2; exit 1; }

device="$(readlink -f -- "$device")"
[[ -b "$device" ]] || die 'Source is not a block device.'
[[ "$(lsblk -dnro TYPE -- "$device")" == disk ]] || die 'Select a whole disk.'
mounts="$(lsblk -nrpo MOUNTPOINT -- "$device" | awk 'NF { print }')"
[[ -z "$mounts" ]] || die 'Source or a descendant is mounted or used as swap.'
parent="$(realpath -e -- "$(dirname -- "$output")")"
[[ -d "$parent" ]] || die 'Output parent must be an existing directory.'
name="$(basename -- "$output")"
[[ "$name" != . && "$name" != .. && "$name" != / ]] || die 'Invalid output directory.'
output="$parent/$name"
[[ ! -e "$output" && ! -L "$output" ]] || die 'Output directory already exists.'

lsblk -o NAME,SIZE,MODEL,TYPE,MOUNTPOINT -- "$device"
echo "Output: $output"
echo 'Plan: check PiShrink -> dd -> check boot residue / zero FAT -> PiShrink (zero ext4) -> zstd. The source disk is read only.'
(( apply )) || { echo 'Dry run. Add --apply to capture.'; exit 0; }
(( EUID == 0 )) || die 'Run with sudo to capture.'
pishrink="${PISHRINK:-pishrink.sh}"
for tool in dd "$pishrink" zstd losetup udevadm lsblk mount umount mountpoint sync python3 stat findmnt; do
  command -v "$tool" >/dev/null || die "Missing command: $tool"
done
[[ -t 0 ]] || die 'Capture requires an interactive terminal to confirm the source.'
read -r -p "Type $device to confirm the source disk: " answer
[[ "$answer" == "$device" ]] || die 'Source was not confirmed.'
# Recheck after the operator has selected the disk.
[[ "$(lsblk -dnro TYPE -- "$device")" == disk ]] || die 'Source disk changed.'
mounts="$(lsblk -nrpo MOUNTPOINT -- "$device" | awk 'NF { print }')"
[[ -z "$mounts" ]] || die 'Source became mounted.'
mkdir -- "$output"
adapter="$output/pishrink-file.sh"
python3 "$(dirname -- "${BASH_SOURCE[0]}")/../wsl/prepare-pishrink-snapshot.py" "$(command -v "$pishrink")" "$adapter" --file
raw="$output/template.img"
archive="$output/template.img.zst"
echo 'Capturing the card.'
dd if="$device" of="$raw" bs=4M iflag=fullblock status=progress conv=fsync
echo "Checking boot residue and zeroing free FAT space."
bash "$(dirname -- "${BASH_SOURCE[0]}")/zero-boot-free-space.sh" "$raw"
echo 'Shrinking the captured image.'
bash "$adapter" -n "$raw"
rm -- "$adapter"
echo 'Compressing the image.'
zstd -T0 -3 -o "$archive" -- "$raw"
zstd -t -- "$archive"
rm -- "$raw"
echo "Ready: $archive"
