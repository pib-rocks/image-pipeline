#!/usr/bin/env bash
set -Eeuo pipefail

fail() { printf '[pib-workspace-recovery] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage:
  repair-pib-workspace.sh prepare
  repair-pib-workspace.sh check UUID
  repair-pib-workspace.sh restore

Run as root in the selected WSL distro. `prepare` backs up /etc/fstab and
comments only the active entry for the unique ext4 filesystem labelled
pib-storage. After WSL shutdown and a bare VHDX attach, `check` runs e2fsck
only after verifying the UUID is ext4, labelled pib-storage, and unmounted
in every mount namespace visible to that distro. Always run `restore` after
the check, including when e2fsck reports unresolved errors.
EOF
}

[[ ${EUID:-$(id -u)} -eq 0 ]] || fail 'run this helper as root (the Windows wrapper does this).'
command -v python3 >/dev/null || fail 'python3 is required to edit /etc/fstab without losing formatting.'

FSTAB=/etc/fstab
BACKUP=/etc/fstab.pib-workspace-recovery.bak
MARKER='# PIB_WORKSPACE_RECOVERY_DISABLED '

get_device() {
  local uuid=$1 resolved lines
  [[ $uuid =~ ^[0-9a-fA-F-]{36}$ ]] || fail 'invalid filesystem UUID.'
  resolved=$(blkid -U "$uuid") || fail "could not resolve filesystem UUID $uuid."
  [[ -b $resolved ]] || fail "UUID $uuid did not resolve to a block device."
  lines=$(lsblk --noheadings --raw --paths --nodeps --output PATH,FSTYPE,LABEL,UUID "$resolved") || fail 'lsblk could not inspect the selected filesystem.'
  mapfile -t rows <<<"$lines"
  [[ ${#rows[@]} -eq 1 ]] || fail "expected one block device for UUID $uuid; found ${#rows[@]}."
  read -r device fstype label actual_uuid <<<"${rows[0]}"
  [[ $fstype == ext4 && $label == pib-storage && ${actual_uuid,,} == ${uuid,,} ]] || fail "UUID $uuid is not the expected ext4 filesystem labelled pib-storage."
  printf '%s\n' "$device"
}

prepare() {
  [[ -f $FSTAB && ! -L $FSTAB ]] || fail '/etc/fstab is missing, not a regular file, or is a symbolic link; refusing to edit it.'
  [[ ! -e $BACKUP && ! -L $BACKUP ]] || fail "recovery backup already exists at $BACKUP; inspect the earlier recovery before continuing."
  local candidates uuid
  mapfile -t candidates < <(lsblk --noheadings --raw --output FSTYPE,LABEL,UUID --fs)
  local matches=()
  for row in "${candidates[@]}"; do
    read -r fs label id <<<"$row"
    [[ $fs == ext4 && $label == pib-storage && $id =~ ^[0-9a-fA-F-]{36}$ ]] && matches+=("$id")
  done
  [[ ${#matches[@]} -eq 1 ]] || fail "expected exactly one ext4 filesystem labelled pib-storage; found ${#matches[@]}."
  uuid=${matches[0]}
  get_device "$uuid" >/dev/null
  python3 - "$FSTAB" "$BACKUP" "$uuid" "$MARKER" <<'PY'
import os, pathlib, shutil, sys, tempfile
fstab, backup, uuid, marker = map(str, sys.argv[1:])
path = pathlib.Path(fstab)
raw = path.read_bytes()
lines = raw.splitlines(keepends=True)
matches = []
for i, line in enumerate(lines):
    body = line.split(b'#', 1)[0].decode('utf-8', 'surrogateescape').split()
    if len(body) >= 2 and body[0].lower() in ('uuid=' + uuid.lower(), '/dev/disk/by-uuid/' + uuid.lower()) and body[1] == '/mnt/pib-storage':
        matches.append(i)
if len(matches) != 1:
    raise SystemExit(f'expected one active fstab entry for UUID {uuid} at /mnt/pib-storage; found {len(matches)}')
shutil.copy2(path, backup)
i = matches[0]
lines[i] = marker.encode() + lines[i]
fd, tmp = tempfile.mkstemp(prefix='.fstab.pib-recovery.', dir=str(path.parent))
try:
    with os.fdopen(fd, 'wb') as out:
        out.writelines(lines)
        out.flush(); os.fsync(out.fileno())
    os.chmod(tmp, path.stat().st_mode)
    os.replace(tmp, path)
except BaseException:
    try: os.unlink(tmp)
    except FileNotFoundError: pass
    try: os.unlink(backup)
    except FileNotFoundError: pass
    raise
print(uuid)
PY
}

check_fs() {
  local uuid=$1 device mm pid info mounted=0 rc
  device=$(get_device "$uuid")
  mm=$(lsblk --noheadings --raw --output MAJ:MIN --nodeps "$device" | tr -d '[:space:]')
  [[ $mm =~ ^[0-9]+:[0-9]+$ ]] || fail "could not determine device number for $device."
  for file in /proc/[0-9]*/mountinfo; do
    [[ -r $file ]] || continue
    if awk -v mm="$mm" '$3 == mm { found=1 } END { exit !found }' "$file"; then
      printf '[pib-workspace-recovery] Mounted device reference found in %s\n' "$file" >&2
      mounted=1
    fi
  done
  (( mounted == 0 )) || fail "UUID $uuid is mounted in a WSL mount namespace; refusing to run e2fsck. Use wsl --shutdown, attach the VHDX --bare, then retry."
  command -v e2fsck >/dev/null || fail 'e2fsck is unavailable; install e2fsprogs before recovery.'
  printf '[pib-workspace-recovery] Checking unmounted ext4 UUID %s on %s with e2fsck -f -p.\n' "$uuid" "$device" >&2
  set +e
  e2fsck -f -p "$device"
  rc=$?
  set -e
  case $rc in
    0|1) printf '[pib-workspace-recovery] e2fsck_exit_code=%s (filesystem is clean or repaired).\n' "$rc" >&2 ;;
    2) printf '[pib-workspace-recovery] e2fsck_exit_code=2 (repairs made; reboot requested by e2fsck).\n' >&2 ;;
    *) printf '[pib-workspace-recovery] e2fsck_exit_code=%s (errors remain or check failed).\n' "$rc" >&2 ;;
  esac
  return "$rc"
}

restore_fstab() {
  [[ -f $FSTAB && ! -L $FSTAB ]] || fail '/etc/fstab is missing, not a regular file, or is a symbolic link; refusing to restore over it.'
  [[ -f $BACKUP && ! -L $BACKUP ]] || fail "no regular recovery backup found at $BACKUP."
  python3 - "$FSTAB" "$BACKUP" "$MARKER" <<'PY'
import os, pathlib, sys, tempfile
current, backup, marker = map(str, sys.argv[1:])
cur, saved = pathlib.Path(current), pathlib.Path(backup)
before, original = cur.read_bytes(), saved.read_bytes()
tag = marker.encode()
expected = original.splitlines(keepends=True)
idx = [i for i, line in enumerate(expected) if line.startswith(tag)]
if len(idx) != 1:
    raise SystemExit(f'backup does not contain exactly one recovery-marked line (found {len(idx)})')
expected[idx[0]] = expected[idx[0]][len(tag):]
if before != b''.join(expected):
    raise SystemExit('current /etc/fstab differs from the recovery-prepared version; preserving both files for manual review')
tmpfd, tmp = tempfile.mkstemp(prefix='.fstab.pib-recovery-restore.', dir=str(cur.parent))
try:
    with os.fdopen(tmpfd, 'wb') as out:
        out.write(original); out.flush(); os.fsync(out.fileno())
    os.chmod(tmp, saved.stat().st_mode)
    os.replace(tmp, cur)
    saved.unlink()
except BaseException:
    try: os.unlink(tmp)
    except FileNotFoundError: pass
    raise
PY
  printf '[pib-workspace-recovery] Restored the original /etc/fstab and removed the recovery backup.\n' >&2
}

case ${1:-} in
  prepare) [[ $# -eq 1 ]] || { usage >&2; exit 2; }; prepare ;;
  check) [[ $# -eq 2 ]] || { usage >&2; exit 2; }; check_fs "$2" ;;
  restore) [[ $# -eq 1 ]] || { usage >&2; exit 2; }; restore_fstab ;;
  *) usage >&2; exit 2 ;;
esac
