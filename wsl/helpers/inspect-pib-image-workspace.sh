#!/usr/bin/env bash
set -Eeuo pipefail

CURRENT_STEP='workspace argument validation'
on_unhandled_error() {
  local status="$1" line="$2"
  trap - ERR
  printf '[pib-image-workspace] ERROR: command failed at inspect-pib-image-workspace.sh:%s (exit %s) during %s. Check the diagnostic immediately above.\n' "$line" "$status" "$CURRENT_STEP" >&2
  exit "$status"
}
trap 'on_unhandled_error "$?" "$LINENO"' ERR

default_workspace=/mnt/pib-storage/pib-work
if [[ $# -gt 1 ]]; then
  echo "Usage: $0 [WORKSPACE_DIRECTORY]" >&2
  exit 2
fi
workspace=${1:-$default_workspace}
explicit_workspace=0
[[ $# -eq 0 ]] || explicit_workspace=1
if [[ "$explicit_workspace" -eq 0 ]] && ! mountpoint -q /mnt/pib-storage; then
  echo 'The default external workspace mount /mnt/pib-storage is not mounted.' >&2
  exit 3
fi
[[ -d "$workspace" ]] || { echo "Workspace directory does not exist: $workspace" >&2; exit 2; }
workspace=$(realpath -e -- "$workspace")

CURRENT_STEP='workspace mount and capacity inspection'
mount_target=$(findmnt -T "$workspace" -n -o TARGET)
if [[ "$mount_target" == / && "$explicit_workspace" -eq 0 ]]; then
  echo "The default workspace resolves to the WSL root filesystem; is /mnt/pib-storage mounted?" >&2
  exit 3
fi

echo 'WORKSPACE_MOUNT'
findmnt -T "$workspace" -o SOURCE,TARGET,FSTYPE,OPTIONS
echo 'WORKSPACE_CAPACITY'
df -hT -- "$workspace"
echo 'FILES_LARGER_THAN_1G (bytes, path)'
CURRENT_STEP='workspace file inventory'
find "$workspace" -xdev -type f -size +1G -printf '%s\t%p\n' | sort -n
for subdir in captures work prepared; do
  path="$workspace/$subdir"
  [[ -d "$path" ]] || continue
  echo "${subdir^^}_FILES (bytes, path)"
  find "$path" -maxdepth 2 -type f -printf '%s\t%p\n' | sort -n
done
echo 'WORKSPACE_USAGE'
CURRENT_STEP='workspace usage measurement'
du -sh -- "$workspace"
