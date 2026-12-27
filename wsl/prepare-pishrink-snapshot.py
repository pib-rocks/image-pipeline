#!/usr/bin/env python3
"""Prepare the supported PiShrink for a captured file or disposable snapshot."""
import sys
from pathlib import Path

file_mode = len(sys.argv) == 4 and sys.argv[3] == "--file"
if len(sys.argv) != (4 if file_mode else 3):
    raise SystemExit("Usage: prepare-pishrink-snapshot.py SOURCE DESTINATION [--file]")
source, destination = map(Path, sys.argv[1:3])
text = source.read_text(encoding="utf-8")
changes = {'version="v26.03.16"': 'version="v26.03.16"'}
if not file_mode:
    changes['if [[ ! -f "$img" ]]; then'] = 'if [[ ! -b "$img" ]]; then'
    changes['truncate -s "$endresult" "$img"'] = 'printf "%s\\n" "$endresult" > "$PIB_PISHRINK_SIZE_FILE"'
condition = 'if [[ $currentsize -eq $minsize ]]; then'
changes[condition] = r"""
# ext4 may reserve a fraction of free clusters for kernel operations.
# Temporarily release that reserve on this disposable filesystem only.
pib_zero_ext4() (
  local dir="$1" device device_path reserve="" original="" file="" error blocksize
  error="$(mktemp)" || exit 1
  finish_zero() {
    local rc=$?
    [[ -z "$file" ]] || rm -f -- "$file" || rc=1
    if [[ -n "$original" ]]; then printf '%s\n' "$original" > "$reserve" || rc=1; fi
    rm -f -- "$error" || rc=1
    exit "$rc"
  }
  trap finish_zero EXIT
  [[ -b "$loopback" ]] || { echo "Expected a block device." >&2; exit 1; }
  [[ "$(findmnt -nr -o FSTYPE --mountpoint "$dir")" == ext4 ]] || { echo "Expected an ext4 mountpoint." >&2; exit 1; }
  device="$(findmnt -nr -o MAJ:MIN --mountpoint "$dir")" || exit 1
  [[ "$device" == "$(lsblk -dnro MAJ:MIN -- "$loopback")" ]] || { echo "Unexpected ext4 device." >&2; exit 1; }
  device_path="$(readlink -f -- "/sys/dev/block/$device")" || exit 1
  device="$(basename -- "$device_path")" || exit 1
  reserve="/sys/fs/ext4/$device/reserved_clusters"
  if [[ -f "$reserve" ]]; then
    original="$(cat -- "$reserve")" || exit 1
    printf '0\n' > "$reserve" || exit 1
  fi
  echo "Zeroing verified ext4 mount: $dir"
  file="$(mktemp "$dir/.pib-zero-ext4.XXXXXX")" || exit 1
  if LC_ALL=C dd if=/dev/zero of="$file" bs=4M status=none 2>"$error"; then
    echo "Unexpected end of ext4 zero-fill." >&2
    exit 1
  fi
  grep -qi 'No space left on device' "$error" || { cat "$error" >&2; exit 1; }
  if [[ "$(stat -f -c %f -- "$dir")" != 0 ]]; then
    # Finish the last partial allocation using filesystem-sized writes.
    blocksize="$(stat -f -c %S -- "$dir")" || exit 1
    if LC_ALL=C dd if=/dev/zero of="$file" bs="$blocksize" oflag=append,direct conv=notrunc status=none 2>"$error"; then
      echo "Unexpected end of ext4 tail fill." >&2; exit 1
    fi
    grep -qi 'No space left on device' "$error" || { cat "$error" >&2; exit 1; }
  fi
  [[ "$(stat -f -c %f -- "$dir")" == 0 ]] || { echo "Backing storage exhausted before ext4: free=$(stat -f -c %f -- "$dir")." >&2; exit 1; }
  sync -f "$dir" || exit 1
  rm -f -- "$file" || exit 1
  file=""
  sync -f "$dir" || exit 1
)
if [[ $currentsize -eq $minsize ]]; then
  (
    zero_mount="$(mktemp -d)" || exit 1
    finish_mount() {
      local rc=$?
      if mountpoint -q "$zero_mount"; then umount -- "$zero_mount" || exit 1; fi
      rmdir -- "$zero_mount" || rc=1
      exit "$rc"
    }
    trap finish_mount EXIT
    mount -- "$loopback" "$zero_mount" || exit 1
    pib_zero_ext4 "$zero_mount" || exit 1
  ) || { echo "Could not zero free ext4 blocks." >&2; exit 1; }
"""
changes['    cat /dev/zero > "$mountdir/PiShrink_zero_file" 2>/dev/null\n    info "Zeroed $(ls -lh "$mountdir/PiShrink_zero_file" | cut -d \' \' -f 5)"\n    rm -f "$mountdir/PiShrink_zero_file"'] = '    pib_zero_ext4 "$mountdir" || { echo "Could not zero free ext4 blocks." >&2; umount "$mountdir"; exit 1; }'
for old, new in changes.items():
    if text.count(old) != 1:
        raise SystemExit(f"Unsupported PiShrink: expected exactly one occurrence of {old!r}")
    text = text.replace(old, new, 1)
destination.write_text(text, encoding="utf-8")
