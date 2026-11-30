#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
SCRIPT_STARTED_NS="$(date +%s%N)"
CURRENT_STEP='workspace validation'
VERIFY_TEMP=''

now_ns() { date +%s%N; }
elapsed_ms() { printf '%s' "$((( $(now_ns) - $1 ) / 1000000))"; }

DEVICE="${1:-}"
PARTIAL="${2:-}"
EXPECTED_BYTES="${3:-}"
EXPECTED_SERIAL="${4:-}"

fail() { printf '[pib-capture-resume] ERROR: %s\n' "$*" >&2; exit 1; }
on_unhandled_error() {
  local status="$1" line="$2"
  trap - ERR
  printf '[pib-capture-resume] ERROR: unexpected command failure at resume-pib-image-capture.sh:%s (exit %s) during %s. Review that source line and the shell output immediately above.\n' "$line" "$status" "$CURRENT_STEP" >&2
  exit "$status"
}
on_signal() {
  printf '[pib-capture-resume] ERROR: interrupted by %s during %s; existing capture artifacts, if any, were left for recovery.\n' "$1" "$CURRENT_STEP" >&2
  exit "$2"
}
cleanup_runtime() {
  local status=$?
  trap - EXIT ERR
  if [[ -n "$VERIFY_TEMP" && -e "$VERIFY_TEMP" ]]; then
    rm -f -- "$VERIFY_TEMP" || printf '[pib-capture-resume] WARNING: could not remove temporary verification block %s.\n' "$VERIFY_TEMP" >&2
  fi
  if (( status != 0 )); then
    printf '[pib-capture-resume] Resume stopped during %s (exit %s). Existing capture artifacts were left for recovery.\n' "$CURRENT_STEP" "$status" >&2
  fi
  exit "$status"
}
trap cleanup_runtime EXIT
trap 'on_unhandled_error "$?" "$LINENO"' ERR
trap 'on_signal SIGINT 130' INT
trap 'on_signal SIGTERM 143' TERM
[[ $EUID -eq 0 ]] || fail 'run this helper as root in WSL.'
command -v blkid >/dev/null 2>&1 || fail 'required command is missing: blkid; install util-linux in the WSL distribution.'
WORKSPACE_MOUNT='/mnt/pib-storage'
mkdir -p -- "$WORKSPACE_MOUNT"
if mountpoint -q -- "$WORKSPACE_MOUNT"; then
  read -r MOUNTED_TYPE MOUNTED_LABEL < <(findmnt -n -o FSTYPE,LABEL --target "$WORKSPACE_MOUNT") || fail "could not identify the filesystem mounted at $WORKSPACE_MOUNT."
  [[ "$MOUNTED_TYPE" == ext4 && "$MOUNTED_LABEL" == pib-storage ]] || fail "wrong filesystem mounted at $WORKSPACE_MOUNT; expected ext4 labelled pib-storage."
else
  mapfile -t WORKSPACE_DEVICES < <(blkid -t LABEL=pib-storage -o device 2>/dev/null)
  ((${#WORKSPACE_DEVICES[@]} == 1)) || fail "expected exactly one attached filesystem labelled pib-storage, found ${#WORKSPACE_DEVICES[@]}; attach the intended workspace VHDX and remove ambiguity."
  WORKSPACE_DEVICE="${WORKSPACE_DEVICES[0]}"
  WORKSPACE_TYPE="$(blkid -s TYPE -o value "$WORKSPACE_DEVICE" 2>/dev/null || true)"
  [[ "$WORKSPACE_TYPE" == ext4 ]] || fail "filesystem labelled pib-storage is '$WORKSPACE_TYPE', expected ext4."
  mount "$WORKSPACE_DEVICE" "$WORKSPACE_MOUNT" || fail 'could not mount the external image-build workspace; attach its VHDX first.'
  read -r MOUNTED_TYPE MOUNTED_LABEL < <(findmnt -n -o FSTYPE,LABEL --target "$WORKSPACE_MOUNT") || fail "could not verify the filesystem mounted at $WORKSPACE_MOUNT."
  [[ "$MOUNTED_TYPE" == ext4 && "$MOUNTED_LABEL" == pib-storage ]] || fail "wrong filesystem mounted at $WORKSPACE_MOUNT; expected ext4 labelled pib-storage."
fi
[[ "$DEVICE" =~ ^/dev/[A-Za-z0-9._-]+$ ]] || fail "invalid whole-disk device path: $DEVICE"
[[ -b "$DEVICE" ]] || fail "source is not currently a block device: $DEVICE; attach the reader to a running WSL distribution first."
[[ "$PARTIAL" == *.img.part ]] || fail 'capture path must end in .img.part.'
[[ "$EXPECTED_BYTES" =~ ^[0-9]+$ && "$EXPECTED_SERIAL" =~ ^[A-Za-z0-9._-]+$ ]] || fail 'expected byte size and serial are required.'

FINAL_IMAGE="${PARTIAL%.part}"
CAPTURE_REPORT="$FINAL_IMAGE.capture-report"
if [[ -f "$PARTIAL" && ! -L "$PARTIAL" && ! -e "$FINAL_IMAGE" && ! -L "$FINAL_IMAGE" ]]; then
  WORK_IMAGE="$PARTIAL"
  PUBLISH_IMAGE=yes
elif [[ ! -e "$PARTIAL" && -f "$FINAL_IMAGE" && ! -L "$FINAL_IMAGE" && ! -e "$CAPTURE_REPORT" && ! -L "$CAPTURE_REPORT" ]]; then
  WORK_IMAGE="$FINAL_IMAGE"
  PUBLISH_IMAGE=no
else
  fail 'expected one .img.part, or a full .img awaiting its capture report; refusing ambiguous artifacts.'
fi
LOCK_FILE="$PARTIAL.lock"
exec {LOCK_FD}>"$LOCK_FILE"
flock -n "$LOCK_FD" || fail 'another capture or resume process holds the image lock.'

DEVICE_BYTES="$(blockdev --getsize64 "$DEVICE")" || fail 'could not read source capacity.'
CURRENT_STEP='card identity and capture-state validation'
DEVICE_SERIAL="$(lsblk -dn -o SERIAL "$DEVICE" | tr -d '[:space:]')"
[[ "$DEVICE_BYTES" == "$EXPECTED_BYTES" ]] || fail "source size mismatch: expected $EXPECTED_BYTES, got $DEVICE_BYTES."
[[ "$DEVICE_SERIAL" == "$EXPECTED_SERIAL" ]] || fail "source serial mismatch: expected $EXPECTED_SERIAL, got $DEVICE_SERIAL."
if lsblk -nrpo MOUNTPOINTS "$DEVICE" | grep -q '[^[:space:]]'; then
  fail 'source device or one of its partitions is mounted; refusing to read.'
fi

OFFSET_BYTES="$(stat -c '%s' -- "$WORK_IMAGE")"
[[ "$OFFSET_BYTES" =~ ^[0-9]+$ ]] && (( OFFSET_BYTES > 0 && OFFSET_BYTES <= EXPECTED_BYTES )) || fail 'partial capture has an invalid length.'
if [[ "$PUBLISH_IMAGE" == no ]]; then
  [[ "$OFFSET_BYTES" == "$EXPECTED_BYTES" ]] || fail 'promoted image has an unexpected length; refusing finalization recovery.'
fi
(( OFFSET_BYTES % 512 == 0 )) || fail 'partial capture does not end on a sector boundary.'
(( OFFSET_BYTES >= 4194304 )) || fail 'partial capture is too short to verify its final 4 MiB block.'
[[ ! -e "$CAPTURE_REPORT" && ! -L "$CAPTURE_REPORT" ]] || fail 'capture report already exists; refusing to overwrite a completed artifact.'

REMAINING_BYTES=$((EXPECTED_BYTES - OFFSET_BYTES))
say() { printf '[pib-capture-resume] %s\n' "$*"; }
say "Source: $DEVICE model=$(lsblk -dn -o MODEL "$DEVICE" | sed 's/[[:space:]]*$//') serial=$DEVICE_SERIAL bytes=$DEVICE_BYTES"
VERIFY_BYTES=4194304
VERIFY_OFFSET=$((OFFSET_BYTES - VERIFY_BYTES))
CURRENT_STEP='saved-tail verification'
VERIFY_STARTED_NS="$(now_ns)"
VERIFY_PARTIAL_SHA256="$(tail -c "$VERIFY_BYTES" -- "$WORK_IMAGE" | sha256sum | awk '{print $1}')"
VERIFY_TEMP="$(mktemp "${PARTIAL}.check.XXXXXX")" || fail 'could not create a temporary block-check file.'
if ! dd if="$DEVICE" of="$VERIFY_TEMP" bs=4M \
  iflag=skip_bytes,count_bytes,fullblock skip="$VERIFY_OFFSET" count="$VERIFY_BYTES" status=none; then
  rm -f -- "$VERIFY_TEMP"
  fail 'could not reread the final saved block from the card; capture was not resumed.'
fi
VERIFY_SOURCE_BYTES="$(stat -c '%s' -- "$VERIFY_TEMP")"
VERIFY_SOURCE_SHA256="$(sha256sum -- "$VERIFY_TEMP" | awk '{print $1}')"
rm -f -- "$VERIFY_TEMP"
[[ "$VERIFY_SOURCE_BYTES" == "$VERIFY_BYTES" ]] || fail "card returned only $VERIFY_SOURCE_BYTES bytes for final-block verification."
[[ "$VERIFY_SOURCE_SHA256" == "$VERIFY_PARTIAL_SHA256" ]] || fail "saved final block does not match the card at offset $VERIFY_OFFSET; capture was not resumed."
VERIFY_MS="$(elapsed_ms "$VERIFY_STARTED_NS")"
say "Final block verification passed: offset=$VERIFY_OFFSET bytes=$VERIFY_BYTES sha256=$VERIFY_SOURCE_SHA256 elapsed_ms=$VERIFY_MS."
if (( REMAINING_BYTES > 0 )); then
  CURRENT_STEP='resuming and syncing the card capture'
  say "Resuming $WORK_IMAGE at byte $OFFSET_BYTES; remaining=$REMAINING_BYTES. The source is read only."
  RESUME_STARTED_NS="$(now_ns)"
  dd if="$DEVICE" bs=4M iflag=skip_bytes,count_bytes,fullblock \
    skip="$OFFSET_BYTES" count="$REMAINING_BYTES" status=progress >> "$WORK_IMAGE"
  sync -- "$WORK_IMAGE"
  RESUME_MS="$(elapsed_ms "$RESUME_STARTED_NS")"
else
  say 'The saved partial already has the complete expected length; finalizing after the verified tail check.'
  RESUME_MS=0
fi
CURRENT_STEP='hashing and publishing the capture report'
CAPTURED_BYTES="$(stat -c '%s' -- "$WORK_IMAGE")"
[[ "$CAPTURED_BYTES" == "$EXPECTED_BYTES" ]] || fail "resumed capture size mismatch: expected $EXPECTED_BYTES, got $CAPTURED_BYTES. Partial data was retained."

HASH_STARTED_NS="$(now_ns)"
CAPTURE_SHA256="$(sha256sum -- "$WORK_IMAGE" | awk '{print $1}')"
HASH_MS="$(elapsed_ms "$HASH_STARTED_NS")"
TOTAL_MS="$(elapsed_ms "$SCRIPT_STARTED_NS")"
REPORT_PART="$CAPTURE_REPORT.part"
[[ ! -L "$REPORT_PART" && ( ! -e "$REPORT_PART" || -f "$REPORT_PART" ) ]] || fail 'temporary capture report is not a regular file.'
printf 'captured_at_utc=%s\nbytes=%s\nsha256=%s\ncapture_resumed=yes\nresume_offset_bytes=%s\nresume_prefix_verified_bytes=%s\nresume_prefix_verified_sha256=%s\nresume_prefix_verify_elapsed_ms=%s\nresume_elapsed_ms=%s\nfull_capture_hash_elapsed_ms=%s\nresume_total_elapsed_ms=%s\n' \
  "$(date -u +%FT%TZ)" "$CAPTURED_BYTES" "$CAPTURE_SHA256" "$OFFSET_BYTES" "$VERIFY_BYTES" "$VERIFY_SOURCE_SHA256" "$VERIFY_MS" "$RESUME_MS" "$HASH_MS" "$TOTAL_MS" > "$REPORT_PART"
chmod 0600 -- "$REPORT_PART"
if [[ "$PUBLISH_IMAGE" == yes ]]; then mv -- "$PARTIAL" "$FINAL_IMAGE"; fi
mv -- "$REPORT_PART" "$CAPTURE_REPORT"
sync -- "$FINAL_IMAGE"
sync -- "$CAPTURE_REPORT"
say "Capture complete: $FINAL_IMAGE bytes=$CAPTURED_BYTES sha256=$CAPTURE_SHA256."
say "resume_prefix_verify_elapsed_ms=$VERIFY_MS resume_elapsed_ms=$RESUME_MS full_capture_hash_elapsed_ms=$HASH_MS total_elapsed_ms=$TOTAL_MS."
