#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd -P)"
dir=$(mktemp -d /tmp/pib-dm-experiment.XXXXXX)
name="pib-test-$$"
base_loop= cow_loop= result_loop= part= snapshot= mountdir="$dir/mount"
cleanup() {
  mountpoint -q "$mountdir" && umount "$mountdir" || true
  [[ -z "$part" ]] || dmsetup remove --retry "$part" || return 1
  if [[ -n "$snapshot" ]] && dmsetup info "${snapshot}1" >/dev/null 2>&1; then
    dmsetup remove --retry "${snapshot}1" || return 1
  fi
  [[ -z "$snapshot" ]] || dmsetup remove --retry "$snapshot" || return 1
  [[ -z "$result_loop" ]] || losetup -d "$result_loop" || true
  [[ -z "$cow_loop" ]] || losetup -d "$cow_loop" || true
  [[ -z "$base_loop" ]] || losetup -d "$base_loop" || true
  rm -rf -- "$dir"
}
trap cleanup EXIT
mkdir "$mountdir"
truncate -s 512M "$dir/base.img"
parted -s "$dir/base.img" mklabel msdos mkpart primary ext4 1MiB 100%
start=$(parted -sm "$dir/base.img" unit s print | awk -F: '$1==1 {gsub(/s/,"",$2);print $2}')
length=$(parted -sm "$dir/base.img" unit s print | awk -F: '$1==1 {gsub(/s/,"",$4);print $4}')
base_loop=$(losetup --find --show --offset "$((start * 512))" --sizelimit "$((length * 512))" "$dir/base.img")
mkfs.ext4 -q -F "$base_loop"
mount "$base_loop" "$mountdir"
mkdir -p "$mountdir/etc"
printf '#!/bin/sh\nexit 0\n' > "$mountdir/etc/rc.local"
dd if=/dev/urandom of="$mountdir/deleted-data" bs=1M count=8 status=none
sync
umount "$mountdir"
losetup -d "$base_loop"
base_loop=
before=$(sha256sum "$dir/base.img" | cut -d' ' -f1)
base_loop=$(losetup --find --show --read-only "$dir/base.img")
truncate -s 256M "$dir/changes.img"
cow_loop=$(losetup --find --show "$dir/changes.img")
snapshot="${name}-snapshot"
dmsetup create "$snapshot" --table "0 $((512 * 1024 * 1024 / 512)) snapshot $base_loop $cow_loop P 8"
probe_loop=$(losetup --find --show --offset "$((start * 512))" "/dev/mapper/$snapshot")
echo "loop_on_snapshot=$probe_loop"
losetup -d "$probe_loop"
part="${name}-part"
dmsetup create "$part" --table "0 $length linear /dev/mapper/$snapshot $start"
mount "/dev/mapper/$part" "$mountdir"
rm "$mountdir/deleted-data"
printf 'new content\n' > "$mountdir/changed"
sync
umount "$mountdir"
dmsetup remove "$part"
part=
pishrink=${PIB_PISHRINK:-$(command -v pishrink.sh || true)}
[[ -n "$pishrink" && -x "$pishrink" ]] || { echo 'Set PIB_PISHRINK or install pishrink.sh in PATH.' >&2; exit 2; }
python3 "$REPO_ROOT/wsl/prepare-pishrink-snapshot.py" "$pishrink" "$dir/pishrink-snapshot.sh"
printf '%s\n' $((512 * 1024 * 1024)) > "$dir/size"
PIB_PISHRINK_SIZE_FILE="$dir/size" bash "$dir/pishrink-snapshot.sh" -n "/dev/mapper/$snapshot"
endbytes=$(cat "$dir/size")
dd if="/dev/mapper/$snapshot" bs=1M iflag=count_bytes count="$endbytes" status=none | zstd -q -o "$dir/result.img.zst"
zstd -tq "$dir/result.img.zst"
zstd -dq "$dir/result.img.zst" -o "$dir/result.img"
result_loop=$(losetup --find --show --offset "$((start * 512))" "$dir/result.img")
e2fsck -fn "$result_loop" >/dev/null
mount -o ro,noload "$result_loop" "$mountdir"
[[ ! -e "$mountdir/deleted-data" && $(cat "$mountdir/changed") == 'new content' ]]
grep -q 'PiShrink' "$mountdir/etc/rc.local"
umount "$mountdir"
losetup -d "$result_loop"
result_loop=
after=$(sha256sum "$dir/base.img" | cut -d' ' -f1)
[[ "$before" == "$after" ]]
printf 'base_sha256_unchanged=%s\n' "$after"
printf 'original_bytes=%s shrunk_bytes=%s cow_allocated_bytes=%s compressed_bytes=%s\n' "$(stat -c %s "$dir/base.img")" "$endbytes" "$(du -B1 "$dir/changes.img" | cut -f1)" "$(stat -c %s "$dir/result.img.zst")"
