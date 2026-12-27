#!/usr/bin/env bash
set -Eeuo pipefail
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
dir="$(mktemp -d)"
loop=""
cleanup() {
  if mountpoint -q "$dir/mount"; then umount "$dir/mount" || return 1; fi
  [[ -z "$loop" ]] || losetup -d "$loop" || true
  rm -rf -- "$dir"
}
trap cleanup EXIT
mkdir "$dir/mount"
truncate -s 256M "$dir/test.img"
parted -s "$dir/test.img" mklabel msdos mkpart primary ext4 1MiB 100%
start="$(parted -sm "$dir/test.img" unit s print | awk -F: '$1==1 {gsub(/s/,"",$2);print $2}')"
loop="$(losetup --find --show --offset "$((start * 512))" "$dir/test.img")"
mkfs.ext4 -q -F "$loop"
mount "$loop" "$dir/mount"
printf '#!/bin/sh\nexit 0\n' > "$dir/mount/rc.local"
mkdir -p "$dir/mount/etc"
mv "$dir/mount/rc.local" "$dir/mount/etc/rc.local"
python3 - "$dir/mount/secret" <<'PYTEST'
import sys
with open(sys.argv[1], 'wb') as f:
    f.write(b'PIB_UNIQUE_DELETED_SECRET_2147' * 100000)
PYTEST
sync -f "$dir/mount"
rm "$dir/mount/secret"
sync -f "$dir/mount"
umount "$dir/mount"
losetup -d "$loop"; loop=""
pishrink="${PIB_PISHRINK:-$(command -v pishrink.sh || true)}"
[[ -n "$pishrink" ]] || { echo 'Install supported pishrink.sh.' >&2; exit 2; }
python3 "$repo/wsl/prepare-pishrink-snapshot.py" "$pishrink" "$dir/adapter" --file
grep -aFq 'PIB_UNIQUE_DELETED_SECRET_2147' "$dir/test.img" || { echo 'Raw marker missing.' >&2; exit 1; }
original_size="$(stat -c %s "$dir/test.img")"
cp --reflink=auto "$dir/test.img" "$dir/normal.img"
bash "$dir/adapter" -n "$dir/normal.img" | tee "$dir/normal.log"
grep -q 'Zeroing verified ext4 mount:' "$dir/normal.log"
(( $(stat -c %s "$dir/normal.img") < original_size )) || { echo 'Image did not shrink.' >&2; exit 1; }
# Force the already-minimal branch without depending on resize2fs estimates.
python3 - "$dir/adapter" <<'PYTEST'
from pathlib import Path
import sys
p=Path(sys.argv[1]); s=p.read_text()
old='if [[ $currentsize -eq $minsize ]]; then'
assert s.count(old)==1
p.write_text(s.replace(old, 'if [[ $currentsize -eq $currentsize ]]; then', 1))
PYTEST
bash "$dir/adapter" -n "$dir/test.img" | tee "$dir/minimal.log"
grep -q 'Zeroing verified ext4 mount:' "$dir/minimal.log"
python3 - "$dir/test.img" "$dir/normal.img" <<'PYTEST'
import sys
marker=b'PIB_UNIQUE_DELETED_SECRET_2147'
for path in sys.argv[1:]:
    with open(path, 'rb') as f:
        tail=b''
        while chunk := f.read(1024*1024):
            assert marker not in tail+chunk, 'Deleted data remains in image'
            tail=chunk[-len(marker):]
PYTEST
echo 'PASS: ext4 free blocks zeroed in the already-minimal branch.'
