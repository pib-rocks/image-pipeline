#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

CURRENT_STEP='argument and path validation'
on_unhandled_error() {
  local status="$1" line="$2"
  trap - ERR
  printf '[pib-image-move] ERROR: command failed at move-pib-image-artifact.sh:%s (exit %s) during %s. Inspect source, destination, and the diagnostic immediately above.\n' "$line" "$status" "$CURRENT_STEP" >&2
  exit "$status"
}
trap 'on_unhandled_error "$?" "$LINENO"' ERR

if [[ $# -ne 2 ]]; then
  echo "Usage: $0 SOURCE_FILE DESTINATION_FILE" >&2
  exit 2
fi

source_path=$1
destination=$2
[[ ! -L "$source_path" && -f "$source_path" ]] || { echo "Source must be a regular, non-symlink file: $source_path" >&2; exit 2; }
source_path=$(realpath -e -- "$source_path")
destination_dir=$(dirname -- "$destination")
[[ -d "$destination_dir" ]] || { echo "Destination directory does not exist: $destination_dir" >&2; exit 2; }
destination_dir=$(realpath -e -- "$destination_dir")
destination="$destination_dir/$(basename -- "$destination")"
partial="$destination.part"
if [[ -e "$destination" || -L "$destination" || -e "$partial" || -L "$partial" ]]; then
  echo "Destination or partial file already exists; refusing to overwrite: $destination" >&2
  exit 2
fi

CURRENT_STEP='recording source identity'
source_stat=$(stat -c '%s:%y:%i' -- "$source_path")
source_size=${source_stat%%:*}
CURRENT_STEP='copying to the partial destination'
echo "Copying $source_path to $destination"
stream_hash=$(dd if="$source_path" bs=16M iflag=fullblock status=progress | tee -- "$partial" | sha256sum | awk '{print $1}')
sync -f "$partial"
CURRENT_STEP='verifying the copied destination'
partial_hash=$(sha256sum -- "$partial" | awk '{print $1}')
partial_size=$(stat -c %s -- "$partial")
if [[ "$partial_hash" != "$stream_hash" || "$partial_size" != "$source_size" ]]; then
  echo "Copy verification failed; source and partial file were retained: $partial" >&2
  exit 1
fi
if [[ "$(stat -c '%s:%y:%i' -- "$source_path")" != "$source_stat" ]]; then
  echo "Source changed while copying; source and verified partial were retained: $partial" >&2
  exit 1
fi

# GNU mv's no-clobber mode plus the postcondition handles a destination that
# appeared after the initial check without replacing it.
CURRENT_STEP='publishing the verified destination'
mv --no-clobber -- "$partial" "$destination"
if [[ -e "$partial" || ! -f "$destination" ]]; then
  echo "Could not promote the verified copy without overwriting; source retained: $source_path" >&2
  exit 1
fi
sync -f "$destination"
sync -f "$destination_dir"
CURRENT_STEP='checking the source before removal'
if [[ "$(stat -c '%s:%y:%i' -- "$source_path")" != "$source_stat" ]]; then
  echo "Source changed before cleanup; verified destination and source were retained: $destination" >&2
  exit 1
fi
CURRENT_STEP='removing the verified source copy'
rm -- "$source_path"
CURRENT_STEP='syncing the source directory'
sync -f "$(dirname -- "$source_path")"
printf 'MOVED bytes=%s sha256=%s destination=%s\n' "$source_size" "$partial_hash" "$destination"
