#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd -P)"
dir=$(mktemp -d /var/tmp/pib-dm-pipeline-test.XXXXXX)
loop= mountdir="$dir/mount"
cleanup() {
  mountpoint -q "$mountdir" && umount "$mountdir" || true
  [[ -z "$loop" ]] || losetup -d "$loop" || true
  for work in "$dir"/workspace/work/pib-image-work.*; do
    [[ -d "$work" ]] || continue
    if dmsetup info "pib-image-$(basename "$work")" >/dev/null 2>&1; then
      echo "Preserving test directory because its snapshot is still active: $dir" >&2
      return 1
    fi
  done
  rm -rf -- "$dir"
}
trap cleanup EXIT
mkdir -p "$mountdir" "$dir/bin" "$dir/workspace" "$dir/output"
truncate -s 1G "$dir/source.img"
parted -s "$dir/source.img" mklabel msdos mkpart primary fat32 1MiB 129MiB mkpart primary ext4 129MiB 100%
loop=$(losetup --find --show --partscan "$dir/source.img")
udevadm settle
mkfs.vfat -F 32 "${loop}p1" >/dev/null
mkfs.ext4 -q -F "${loop}p2"
mount "${loop}p1" "$mountdir"
touch "$mountdir/cmdline.txt" "$mountdir/config.txt"
umount "$mountdir"
mount "${loop}p2" "$mountdir"
mkdir -p "$mountdir/etc/cloud/cloud.cfg.d" "$mountdir/usr/bin" "$mountdir/usr/lib/python3/dist-packages/cloudinit/config" "$mountdir/home/pib/app" "$mountdir/var" "$mountdir/etc"
printf 'VERSION_CODENAME=trixie\nPRETTY_NAME="Fixture"\n' > "$mountdir/etc/os-release"
touch "$mountdir/etc/passwd" "$mountdir/etc/rpi-issue" "$mountdir/usr/bin/bash" "$mountdir/usr/lib/python3/dist-packages/cloudinit/config/cc_raspberry_pi.py"
printf '#!/bin/sh\n' > "$mountdir/usr/bin/cloud-init"
chmod +x "$mountdir/usr/bin/cloud-init"
printf 'pib5edu\n' > "$mountdir/etc/pib_hardware_variant"
printf 'source\n' > "$mountdir/etc/hostname"
printf '127.0.0.1 localhost\n' > "$mountdir/etc/hosts"
printf 'datasource_list: [NoCloud, None]\n  NoCloud:\n    seedfrom: file:///boot/firmware\n' > "$mountdir/etc/cloud/cloud.cfg.d/99_raspberry-pi.cfg"
printf '#!/bin/sh\nexit 0\n' > "$mountdir/etc/rc.local"
sync
umount "$mountdir"
losetup -d "$loop"
loop=
before=$(sha256sum "$dir/source.img" | cut -d' ' -f1)
printf '#!/bin/sh\necho "ELF 64-bit ARM aarch64"\n' > "$dir/bin/file"
chmod +x "$dir/bin/file"
printf 'y\n\n' | script -q -e -c "env PATH='$dir/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' bash '$REPO_ROOT/wsl/build-pib-image.sh' --source-image '$dir/source.img' --workspace-dir '$dir/workspace' --compressed-output-dir '$dir/output' --name fixture" /dev/null
[[ "$before" == "$(sha256sum "$dir/source.img" | cut -d' ' -f1)" ]]
zstd -tq "$dir/output/fixture.img.zst"
test -f "$dir/output/pib-images.rpi-imager-manifest"
test ! -e "$dir/workspace/prepared/fixture.img"
zstd -dc "$dir/output/fixture.img.zst" > "$dir/default-extracted.img"
python3 - "$dir/default-extracted.img" "$dir/output/fixture.img.zst" "$dir/output/fixture.rpi-imager-manifest" <<'PY'
import hashlib, json, sys
raw, compressed, manifest = sys.argv[1:]
entry = json.load(open(manifest, encoding='utf-8'))['os_list'][0]
for path, key in ((raw, 'extract_sha256'), (compressed, 'image_download_sha256')):
    with open(path, 'rb') as f:
        assert hashlib.file_digest(f, 'sha256').hexdigest() == entry[key], key
PY
printf 'y\n\n' | script -q -e -c "env PATH='$dir/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' bash '$REPO_ROOT/wsl/build-pib-image.sh' --source-image '$dir/source.img' --workspace-dir '$dir/workspace' --compressed-output-dir '$dir/output' --seekable-zstd --verify-archive --name stream" /dev/null
test ! -e "$dir/workspace/prepared/stream.img"
zstd -dc "$dir/output/stream.img.zst" > "$dir/stream-extracted.img"
python3 - "$dir/stream-extracted.img" "$dir/output/stream.img.zst" "$dir/output/stream.rpi-imager-manifest" <<'PY'
import hashlib, json, sys
raw, compressed, manifest = sys.argv[1:]
entry = json.load(open(manifest, encoding='utf-8'))['os_list'][0]
for path, key in ((raw, 'extract_sha256'), (compressed, 'image_download_sha256')):
    with open(path, 'rb') as f:
        assert hashlib.file_digest(f, 'sha256').hexdigest() == entry[key], key
PY
echo 'full snapshot pipeline fixture passed; source hash unchanged'
