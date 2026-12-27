#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
SCRIPT_STARTED=$SECONDS

# Capture a USB-attached PIB SD card or reuse a saved raw image, sanitize a
# copy-on-write snapshot, shrink it with PiShrink, and keep Linux working files in WSL.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
DEVICE=""
SOURCE_IMAGE=""
RAW_CAPTURE_PART=""
VERIFY_SOURCE=0
VERIFY_ARCHIVE=0
COMPACT_TEMPLATE_SELECTED=0
OFFLINE_TEMPLATE_SELECTED=0
WORKSPACE_DIR="/var/lib/pib-image-work"
SOURCE_ARCHIVE_DIR=""
OUTPUT_DIR=""
COMPRESSED_OUTPUT_DIR=""
SEEKABLE_ZSTD=0
VERBOSE=0
WORK_PARENT=""
IMAGE_NAME=""
IMAGER_DISTRO="${WSL_DISTRO_NAME:-Ubuntu}"
OPERATOR_COMMENT=""
COMMENT_PROVIDED=0
SKIP_COMMENT=0
BACKEND_VERSION="unknown"
CEREBRA_VERSION="unknown"
OS_VERSION="unknown"
PISHRINK="${PISHRINK:-pishrink.sh}"
MOUNT_BASE=""
WORK_BASE=""
WORK_IMAGE=""
COMPRESSED_PART=""
ROOT_MOUNT=""
BOOT_MOUNT=""
LOOP_BOOT=""
LOOP_ROOT=""
SOURCE_LOOP=""
COW_LOOP=""
SNAPSHOT_NAME=""
REPORT=""
CURRENT_STAGE="initialization"
STAGE_STARTED=$SECONDS
declare -a FAT_ZERO_FILES=()

usage() {
  cat <<'EOF'
build-pib-image.sh - create a sanitized, shrunk PIB template image from a card or raw image.

This WSL2 pipeline reads the selected card or saved raw image without modifying
the input, sanitizes and shrinks a copy-on-write snapshot, and writes a compressed
image and report. Physical capture requires usbipd-win. Both modes
require WSL2, Linux root privileges, and PiShrink.

Usage:
  sudo ./build-pib-image.sh (--device /dev/sdX | --source-image /path/source.img) [options]

Input (choose exactly one):
  --device PATH       Whole SD-card block device as seen by WSL (not a partition).
  --source-image PATH Existing full-card raw image to process; skips USB capture.
  --verify-source     Compare the source image SHA-256 with its adjacent
                      .capture-report; reads the entire source image.
  --verify-archive    Run zstd -t on the compressed image after writing it.
  --compact-template  Remove Docker/containerd state and caches to reduce image size.
  --template-offline  Compatibility alias; preserve state for offline startup (default).
  --comment TEXT      Set the optional image comment without prompting.
  --skip-comment      Skip the optional image comment prompt.
Options:
  --workspace-dir PATH
                      Use PATH as the workspace root. The pipeline creates
                      captures/, prepared/ (reports), and work/ below it.
                      Default: /var/lib/pib-image-work.
  --compressed-output-dir PATH
                      Directory for the .img.zst and matching Imager manifest.
                      May be a WSL Linux path or a Windows drive mounted in WSL;
                      default: the prepared output directory.
  --seekable-zstd     Create the .img.zst as seekable Zstandard (requires t2sz).
  --verbose           Show detailed pipeline and sanitation messages.
  --name NAME         Artifact name prefix (default: pib-template-UTC_TIMESTAMP).
  --pishrink PATH     PiShrink executable (default: pishrink.sh or $PISHRINK).
  --imager-distro NAME
                      WSL distribution name used in Windows image URLs
                      (default: WSL_DISTRO_NAME, or Ubuntu).
  -h, --help          Show this help.

For --device, bind and attach the USB card reader with usbipd-win, then inspect
the candidate device with lsblk. The source identity and size are recorded in
the report; use --verbose to display detailed pipeline messages. The physical
device or supplied image is used as a read-only input.

Artifacts:
  /var/lib/pib-image-work/captures/NAME-source.img
                                  Immutable WSL-local capture (physical-card mode only)
  NAME.img.zst                    Zstandard level 3 image in the selected directory
  NAME.rpi-imager-manifest        Matching Imager manifest beside the compressed image
  NAME-report.txt                 Build log and hashes

For WSL-local compressed output, the manifest references the image through the
Windows WSL UNC path. For a Windows drive output, it uses a local file URL.

The cleanup stage preserves the existing pib password hash. When writing this
prepared image with Imager, leave the username and password fields empty to retain
the existing account while applying other customization settings. For first-time
setup from a fresh Raspberry Pi OS image, configure username pib and its password
in Imager before writing the card.
The default offline cleanup retains Docker/containerd data and caches. The
--compact-template mode removes Docker/containerd state and selected caches to
reduce image size. Secrets embedded in retained PIB deployment configuration
are not audited by cleanup.
EOF
}

fail() {
  printf '[pib-image] ERROR: %s\n' "$*" >&2
  exit 1
}

say() {
  if (( VERBOSE )); then
    printf '[pib-image] %s\n' "$*"
  elif [[ -f "$REPORT" ]]; then
    printf '[pib-image] %s\n' "$*" >> "$REPORT"
  fi
}
progress() { printf '[pib-image] %s\n' "$*"; }
warning() { printf '[pib-image] WARNING: %s\n' "$*" >&2; }

validate_external_workspace_mount() {
  local mount_info filesystem label uuid options
  mountpoint -q /mnt/pib-storage || fail 'external workspace is not mounted at /mnt/pib-storage.'
  mount_info="$(findmnt --noheadings --output FSTYPE,LABEL,UUID,OPTIONS --mountpoint /mnt/pib-storage)" || fail 'could not identify the external workspace mount.'
  read -r filesystem label uuid options <<< "$mount_info"
  [[ "$filesystem" == ext4 && "$label" == pib-storage ]] || fail "external workspace must be ext4 labelled pib-storage; found: $mount_info"
  case ",$options," in
    *,emergency_ro,*) fail 'external workspace ext4 filesystem is in emergency read-only mode (emergency_ro), usually after an I/O error. Refusing to build; preserve the VHDX and inspect storage before recovery. Do not remount it read-write or attempt automatic repair.' ;;
    *,rw,*) ;;
    *) fail 'external workspace is mounted read-only; refusing to start the image pipeline.' ;;
  esac
}

on_unhandled_error() {
  local status="$1" line="$2"
  trap - ERR
  printf '[pib-image] ERROR: unexpected command failure at build-pib-image.sh:%s (exit %s) during %s. Review that source line and the shell output immediately above.\n' "$line" "$status" "$CURRENT_STAGE" >&2
  exit "$status"
}
on_signal() {
  local signal="$1" status="$2"
  printf '[pib-image] ERROR: build interrupted by %s during %s. Any completed capture and diagnostic work files will be kept for recovery.\n' "$signal" "$CURRENT_STAGE" >&2
  exit "$status"
}
trap 'on_unhandled_error "$?" "$LINENO"' ERR
trap 'on_signal SIGINT 130' INT
trap 'on_signal SIGTERM 143' TERM

begin_stage() {
  local next_stage="$1"
  if [[ -n "$CURRENT_STAGE" && "$CURRENT_STAGE" != initialization ]]; then
    say "Stage completed: $CURRENT_STAGE elapsed_seconds=$((SECONDS - STAGE_STARTED))."
  fi
  CURRENT_STAGE="$next_stage"
  STAGE_STARTED=$SECONDS
  progress "Stage started: $CURRENT_STAGE."
}

attach_snapshot_partitions() {
  local layout start1 size1 start2 size2
  layout="$(parted -sm "$SNAPSHOT_DEV" unit s print)" || fail 'could not read snapshot partition table.'
  [[ "$(printf '%s\n' "$layout" | awk -F: '$1 ~ /^[0-9]+$/ {n++} END {print n+0}')" == 2 ]] || fail 'expected exactly two image partitions.'
  read -r start1 size1 < <(printf '%s\n' "$layout" | awk -F: '$1==1 {gsub(/s/,"",$2);gsub(/s/,"",$4);print $2,$4}')
  read -r start2 size2 < <(printf '%s\n' "$layout" | awk -F: '$1==2 {gsub(/s/,"",$2);gsub(/s/,"",$4);print $2,$4}')
  [[ "$start1" =~ ^[0-9]+$ && "$size1" =~ ^[0-9]+$ && "$start2" =~ ^[0-9]+$ && "$size2" =~ ^[0-9]+$ ]] || fail 'invalid snapshot partition geometry.'
  LOOP_BOOT="$(losetup --find --show --offset "$((start1 * 512))" --sizelimit "$((size1 * 512))" "$SNAPSHOT_DEV")" || fail 'could not attach snapshot boot partition.'
  LOOP_ROOT="$(losetup --find --show --offset "$((start2 * 512))" --sizelimit "$((size2 * 512))" "$SNAPSHOT_DEV")" || fail 'could not attach snapshot root partition.'
}

detach_snapshot_partitions() {
  losetup --detach "$LOOP_BOOT" || fail 'could not detach snapshot boot partition.'
  LOOP_BOOT=""
  losetup --detach "$LOOP_ROOT" || fail 'could not detach snapshot root partition.'
  LOOP_ROOT=""
}

git_for_image_repo() {
  local repo="$1"
  shift
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_OPTIONAL_LOCKS=0 GIT_NO_REPLACE_OBJECTS=1 \
    git --no-pager -c "safe.directory=$repo" -c core.fsmonitor=false -C "$repo" "$@"
}

repo_state() {
  local repo="$1" top_level head filters result status
  command -v git >/dev/null 2>&1 || { printf 'unknown unknown'; return; }
  repo="$(realpath -e -- "$repo" 2>/dev/null)" || { printf 'unknown unknown'; return; }
  top_level="$(git_for_image_repo "$repo" rev-parse --show-toplevel 2>/dev/null)" || { printf 'unknown unknown'; return; }
  [[ "$(realpath -e -- "$top_level" 2>/dev/null)" == "$repo" ]] || { printf 'unknown unknown'; return; }
  head="$(git_for_image_repo "$repo" rev-parse --verify 'HEAD^{commit}' 2>/dev/null)" || head=unknown
  [[ "$head" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || head=unknown
  # Git status can execute repository-configured filters. Do not run them as root.
  if filters="$(git_for_image_repo "$repo" config --includes --name-only --get-regexp '^filter\.' 2>/dev/null)"; then
    result=0
  else
    result=$?
  fi
  status=unknown
  if [[ $result -eq 1 && -z "$filters" ]]; then
    if filters="$(git_for_image_repo "$repo" -c core.untrackedCache=false status --porcelain=v1 --untracked-files=normal --ignore-submodules=all 2>/dev/null)"; then
      if [[ -n "$filters" ]]; then status=yes; else status=no; fi
    fi
  fi
  printf '%s %s' "$head" "$status"
}

repo_version() {
  local repo="$1" tag top_level
  command -v git >/dev/null 2>&1 || { printf 'unknown'; return; }
  repo="$(realpath -e -- "$repo" 2>/dev/null)" || { printf 'unknown'; return; }
  git_for_image_repo "$repo" rev-parse --git-dir >/dev/null 2>&1 || { printf 'unknown'; return; }
  top_level="$(git_for_image_repo "$repo" rev-parse --show-toplevel 2>/dev/null)" || { printf 'unknown'; return; }
  # Git can discover a parent checkout; only report this app directory's version.
  [[ "$(realpath -e -- "$top_level" 2>/dev/null)" == "$repo" ]] || { printf 'unknown'; return; }
  tag="$(git_for_image_repo "$repo" tag --points-at 'HEAD^2' 2>/dev/null | head -n 1 || true)"
  [[ -n "$tag" ]] || tag="$(git_for_image_repo "$repo" tag --points-at HEAD 2>/dev/null | head -n 1 || true)"
  if [[ -n "$tag" ]]; then
    printf '%s' "$tag"
  else
    git_for_image_repo "$repo" describe --tags --always 2>/dev/null || printf 'unknown'
  fi
}

while (($#)); do
  case "$1" in
    --device)
      (($# >= 2)) || fail '--device requires a whole-disk path.'
      DEVICE="$2"
      shift 2
      ;;
    --source-image)
      (($# >= 2)) || fail '--source-image requires an existing raw image path.'
      SOURCE_IMAGE="$2"
      shift 2
      ;;
    --verify-source)
      VERIFY_SOURCE=1
      shift
      ;;
    --verify-archive)
      VERIFY_ARCHIVE=1
      shift
      ;;
    --template-offline)
      OFFLINE_TEMPLATE_SELECTED=1
      shift
      ;;
    --compact-template)
      COMPACT_TEMPLATE_SELECTED=1
      shift
      ;;
    --comment)
      (($# >= 2)) || fail '--comment requires a one-line comment.'
      OPERATOR_COMMENT="$2"
      COMMENT_PROVIDED=1
      shift 2
      ;;
    --skip-comment)
      SKIP_COMMENT=1
      shift
      ;;
    --workspace-dir)
      (($# >= 2)) || fail '--workspace-dir requires a path.'
      WORKSPACE_DIR="$2"
      shift 2
      ;;
    --compressed-output-dir)
      (($# >= 2)) || fail '--compressed-output-dir requires a path.'
      COMPRESSED_OUTPUT_DIR="$2"
      shift 2
      ;;
    --seekable-zstd)
      SEEKABLE_ZSTD=1
      shift
      ;;
    --verbose)
      VERBOSE=1
      shift
      ;;
    --name)
      (($# >= 2)) || fail '--name requires a filename prefix.'
      IMAGE_NAME="$2"
      shift 2
      ;;
    --pishrink)
      (($# >= 2)) || fail '--pishrink requires an executable path.'
      PISHRINK="$2"
      shift 2
      ;;
    --imager-distro)
      (($# >= 2)) || fail '--imager-distro requires the WSL distribution name used by Windows.'
      IMAGER_DISTRO="$2"
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    *) fail "unknown option: $1" ;;
  esac
done

(( COMMENT_PROVIDED + SKIP_COMMENT <= 1 )) || fail 'choose either --comment or --skip-comment, not both.'
(( COMPACT_TEMPLATE_SELECTED + OFFLINE_TEMPLATE_SELECTED <= 1 )) || \
  fail 'choose either --compact-template or --template-offline, not both.'
if (( COMMENT_PROVIDED )); then
  [[ -n "$OPERATOR_COMMENT" && "$OPERATOR_COMMENT" != *$'\n'* && "$OPERATOR_COMMENT" != *$'\r'* ]] || \
    fail '--comment must contain one non-empty line.'
fi

[[ -n "$DEVICE" || -n "$SOURCE_IMAGE" ]] || { usage >&2; fail 'choose --device or --source-image.'; }
[[ -z "$DEVICE" || -z "$SOURCE_IMAGE" ]] || fail 'use only one input: --device or --source-image.'
(( ! VERIFY_SOURCE )) || [[ -n "$SOURCE_IMAGE" ]] || fail '--verify-source requires --source-image.'
[[ "$WORKSPACE_DIR" == /* ]] || fail '--workspace-dir must be an absolute WSL path.'
[[ "$WORKSPACE_DIR" != / ]] || fail '--workspace-dir must be a dedicated directory, not the filesystem root.'
[[ "$WORKSPACE_DIR" != *$'\n'* ]] || fail '--workspace-dir cannot contain a newline.'
if [[ "$WORKSPACE_DIR" == /mnt/pib-storage || "$WORKSPACE_DIR" == /mnt/pib-storage/* ]]; then
  validate_external_workspace_mount
fi
workspace_exists=0
[[ -d "$WORKSPACE_DIR" ]] && workspace_exists=1
mkdir -p -- "$WORKSPACE_DIR"
WORKSPACE_DIR="$(realpath -e -- "$WORKSPACE_DIR")"
[[ "$WORKSPACE_DIR" != / ]] || fail '--workspace-dir resolves to the filesystem root; choose a dedicated directory.'
SOURCE_ARCHIVE_DIR="$WORKSPACE_DIR/captures"
OUTPUT_DIR="$WORKSPACE_DIR/prepared"
WORK_PARENT="$WORKSPACE_DIR/work"
mkdir -p -- "$SOURCE_ARCHIVE_DIR"
(( workspace_exists )) || chmod 0755 -- "$WORKSPACE_DIR"
[[ -z "$COMPRESSED_OUTPUT_DIR" || "$COMPRESSED_OUTPUT_DIR" == /* ]] || fail '--compressed-output-dir must be an absolute WSL path.'
[[ "$COMPRESSED_OUTPUT_DIR" != *$'\n'* ]] || fail '--compressed-output-dir cannot contain a newline.'
[[ -z "$IMAGE_NAME" || "$IMAGE_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || fail '--name may contain only letters, digits, dot, underscore, and dash.'
[[ -n "$IMAGER_DISTRO" && "$IMAGER_DISTRO" =~ ^[A-Za-z0-9._-]+$ ]] || fail '--imager-distro must contain only letters, digits, dot, underscore, and dash.'
(( EUID == 0 )) || fail 'run this script with sudo; it needs block-device, loop, and mount access.'
grep -qi 'microsoft-standard-WSL2' /proc/sys/kernel/osrelease || fail 'this pipeline must run inside WSL2.'
required_commands=(lsblk readlink realpath dirname findmnt blockdev dd sha256sum stat df mkdir parted blkid losetup udevadm mount umount mountpoint python3 sync mktemp tee file awk grep sed tr tail wc chmod rm date cut cat touch find zstd flock dmsetup modprobe truncate)
for command_name in "${required_commands[@]}"; do
  command -v "$command_name" >/dev/null 2>&1 || fail "required command is missing: $command_name"
done
modprobe dm-snapshot 2>/dev/null || true  # A built-in target needs no module load.
dmsetup targets | grep -Eq '^snapshot[[:space:]]' || fail 'WSL kernel lacks the dm-snapshot target. Check the active kernel and .wslconfig before capture.'
if (( SEEKABLE_ZSTD )); then
  command -v t2sz >/dev/null 2>&1 || fail 'seekable Zstandard output requires t2sz; install it from https://github.com/martinellimarco/t2sz/releases.'
  command -v nproc >/dev/null 2>&1 || fail 'seekable Zstandard output requires nproc from coreutils.'
fi
command -v "$PISHRINK" >/dev/null 2>&1 || fail "PiShrink executable not found: $PISHRINK"
[[ -f "$SCRIPT_DIR/cleanup-pib.sh" ]] || fail "cleanup script is missing: $SCRIPT_DIR/cleanup-pib.sh"
for helper in cleanup-target.sh cleanup-netplan.sh reset-device-identity.sh; do
  [[ -f "$SCRIPT_DIR/../common/$helper" ]] || fail "Missing common cleanup helper: $helper"
done
if (( COMPACT_TEMPLATE_SELECTED )); then
  [[ -f "$SCRIPT_DIR/cleanup-pib-compact.sh" ]] || fail 'compact cleanup script is missing.'
fi
[[ -f "$SCRIPT_DIR/create-pib-imager-manifest.py" ]] || fail 'Imager manifest generator is missing.'
[[ -f "$SCRIPT_DIR/find-pi-boot-disks.py" ]] || fail 'PIB image scanner is missing.'
[[ -f "$SCRIPT_DIR/prepare-pishrink-snapshot.py" ]] || fail 'snapshot PiShrink adapter is missing.'
[[ -f "$SCRIPT_DIR/hash-image-stream.py" ]] || fail 'image stream hash helper is missing.'

if [[ -n "$DEVICE" ]]; then
  DEVICE="$(readlink -f -- "$DEVICE")" || fail 'could not resolve --device.'
  [[ -b "$DEVICE" ]] || fail "not a block device: $DEVICE"
  [[ "$(lsblk -dnro TYPE -- "$DEVICE")" == disk ]] || fail '--device must be a whole disk, not a partition or loop device.'
  INPUT_BYTES="$(blockdev --getsize64 "$DEVICE")" || fail 'could not read selected device size.'
  (( INPUT_BYTES > 0 )) || fail 'selected device reports zero bytes.'

  # Do not image the WSL system disk, nor any device with a mounted partition.
  ROOT_SOURCE="$(findmnt -nro SOURCE / || true)"
  ROOT_SOURCE="${ROOT_SOURCE%%\[*}"
  if [[ "$ROOT_SOURCE" == /dev/* ]]; then
    ROOT_SOURCE="$(readlink -f -- "$ROOT_SOURCE" 2>/dev/null || printf '%s' "$ROOT_SOURCE")"
    while IFS= read -r root_device; do
      [[ -n "$root_device" ]] || continue
      root_device="$(readlink -f -- "$root_device" 2>/dev/null || printf '%s' "$root_device")"
      [[ "$root_device" != "$DEVICE" ]] || fail 'refusing to image the WSL root disk.'
    done < <(lsblk -snrpo NAME -- "$ROOT_SOURCE" 2>/dev/null || true)
  fi

  MOUNTED_DESCENDANT="$(lsblk -J -o NAME,MOUNTPOINTS -- "$DEVICE" | python3 -c '
import json, sys
def walk(node):
    if any(point for point in (node.get("mountpoints") or [])):
        return node.get("name", "mounted device")
    for child in node.get("children") or []:
        found = walk(child)
        if found:
            return found
data = json.load(sys.stdin)
for disk in data.get("blockdevices", []):
    found = walk(disk)
    if found:
        print(found)
        break
  ')" || fail 'could not inspect selected disk mount state.'
  [[ -z "$MOUNTED_DESCENDANT" ]] || fail "selected disk or a child partition is mounted: $MOUNTED_DESCENDANT"
  DEVICE_INFO="$(lsblk -dnpo NAME,TYPE,SIZE,MODEL,SERIAL,TRAN,RM -- "$DEVICE")"
else
  [[ ! -L "$SOURCE_IMAGE" ]] || fail '--source-image must not be a symbolic link.'
  [[ -f "$SOURCE_IMAGE" ]] || fail "not a regular source image file: $SOURCE_IMAGE"
  SOURCE_IMAGE="$(realpath -e -- "$SOURCE_IMAGE")" || fail 'could not resolve --source-image.'
  INPUT_BYTES="$(stat -c '%s' -- "$SOURCE_IMAGE")" || fail 'could not read source image size.'
  (( INPUT_BYTES > 0 )) || fail 'source image is empty.'
  DEVICE_INFO="source image: $SOURCE_IMAGE"
fi

if [[ -n "$DEVICE" ]]; then
  if PIB_SCAN_JSON="$(python3 "$SCRIPT_DIR/find-pi-boot-disks.py" --device "$DEVICE" 2>&1)"; then
    :
  else
    SCAN_STATUS=$?
    fail "could not validate the selected card before capture (scanner exit $SCAN_STATUS): $PIB_SCAN_JSON"
  fi
  PRE_CAPTURE_VARIANT="$(python3 -c 'import json, sys; data=json.load(sys.stdin); print(data["candidates"][0]["variant"] if data.get("candidates") else "")' <<< "$PIB_SCAN_JSON")" || fail 'could not read the selected card validation result.'
  if [[ -z "$PRE_CAPTURE_VARIANT" ]]; then
    PIB_SCAN_REASON="$(python3 -c 'import json, sys; data=json.load(sys.stdin); print(" ".join(data.get("warnings", [])))' <<< "$PIB_SCAN_JSON")" || PIB_SCAN_REASON=""
    [[ -n "$PIB_SCAN_REASON" ]] || PIB_SCAN_REASON='the card has no Raspberry Pi boot files and supported PIB hardware marker.'
    fail "refusing to capture the selected card: $PIB_SCAN_REASON Install a supported PIB image first (pib4edu, pib4advanced, pib5edu, pib5advanced, or pib5museum), then rescan."
  fi
  say "Pre-capture validation passed: Raspberry Pi boot files and PIB variant $PRE_CAPTURE_VARIANT were found on read-only mounts."
fi

if [[ -n "$DEVICE" ]]; then
  mkdir -p -- "$SOURCE_ARCHIVE_DIR"
  SOURCE_ARCHIVE_DIR="$(realpath -e -- "$SOURCE_ARCHIVE_DIR")"
  SOURCE_ARCHIVE_FS_TYPE="$(findmnt -nro FSTYPE --target "$SOURCE_ARCHIVE_DIR")" || fail 'could not identify the source archive filesystem.'
  case "$SOURCE_ARCHIVE_FS_TYPE" in
    9p|drvfs|fuseblk|ntfs|ntfs3|tmpfs) fail "source archive filesystem is not suitable for persistent image storage: $SOURCE_ARCHIVE_FS_TYPE." ;;
  esac
  [[ -w "$SOURCE_ARCHIVE_DIR" ]] || fail "source archive directory is not writable: $SOURCE_ARCHIVE_DIR"
fi

output_exists=0
[[ -d "$OUTPUT_DIR" ]] && output_exists=1
mkdir -p -- "$OUTPUT_DIR"
OUTPUT_DIR="$(realpath -e -- "$OUTPUT_DIR")"
[[ -w "$OUTPUT_DIR" ]] || fail "output directory is not writable: $OUTPUT_DIR"
OUTPUT_FS_TYPE="$(findmnt -nro FSTYPE --target "$OUTPUT_DIR")" || fail 'could not identify the output filesystem.'
case "$OUTPUT_FS_TYPE" in
  9p|drvfs|fuseblk|ntfs|ntfs3|tmpfs) fail "output filesystem is not suitable for persistent image storage: $OUTPUT_FS_TYPE." ;;
esac
(( output_exists )) || chmod 0755 -- "$OUTPUT_DIR"

mkdir -p -- "$WORK_PARENT"
WORK_PARENT="$(realpath -e -- "$WORK_PARENT")"
WORK_FS_TYPE="$(findmnt -nro FSTYPE --target "$WORK_PARENT")" || fail 'could not identify the WSL working filesystem.'
case "$WORK_FS_TYPE" in
  9p|drvfs|fuseblk|ntfs|ntfs3|tmpfs) fail "working filesystem at $WORK_PARENT is not suitable for large image staging: $WORK_FS_TYPE." ;;
esac
WORK_FS_SOURCE="$(findmnt -nro SOURCE --target "$WORK_PARENT")" || fail 'could not identify the WSL working filesystem source.'
WORK_FS_TARGET="$(findmnt -nro TARGET --target "$WORK_PARENT")" || fail 'could not identify the WSL working mount point.'
if [[ "$WORK_PARENT" == /mnt/pib-storage || "$WORK_PARENT" == /mnt/pib-storage/* ]]; then
  validate_external_workspace_mount
fi
ROOT_FS_SOURCE="$(findmnt -nro SOURCE --target /)" || fail 'could not identify the WSL root filesystem source.'
if [[ "$WORK_FS_TARGET" == / || "$WORK_FS_SOURCE" == "$ROOT_FS_SOURCE" ]]; then
  if [[ "$WORK_PARENT" == /mnt/pib-storage/* ]]; then
    fail 'external workspace is not mounted at /mnt/pib-storage. The Windows launcher can attach the configured VHDX when -WorkspaceDirectory points there; for a direct Bash run, attach the VHDX from Administrator PowerShell and mount its ext4 filesystem by UUID, or choose local storage explicitly.'
  fi
  [[ -t 0 ]] || fail 'local WSL storage requires interactive confirmation.'
  printf 'Workspace %s is on local WSL storage. Continue? [Y/n] ' "$WORK_PARENT" >&2
  IFS= read -r local_storage_confirmation || fail 'could not read the local-storage confirmation from the terminal.'
  local_storage_confirmation="${local_storage_confirmation%$'\r'}"
  case "$local_storage_confirmation" in
    ''|y|Y) ;;
    n|N) fail 'local WSL storage was declined.' ;;
    *) fail "invalid local-storage confirmation; expected y, n, or Enter, received $(printf '%q' "$local_storage_confirmation")." ;;
  esac
fi
AVAILABLE_WORK_BYTES="$(df -B1 --output=avail "$WORK_PARENT" | tail -n 1 | tr -d '[:space:]')"
COMPRESSED_OUTPUT_DIR="${COMPRESSED_OUTPUT_DIR:-$OUTPUT_DIR}"
compressed_output_exists=0
[[ -d "$COMPRESSED_OUTPUT_DIR" ]] && compressed_output_exists=1
mkdir -p -- "$COMPRESSED_OUTPUT_DIR"
COMPRESSED_OUTPUT_DIR="$(realpath -e -- "$COMPRESSED_OUTPUT_DIR")"
[[ -w "$COMPRESSED_OUTPUT_DIR" ]] || fail "compressed output directory is not writable: $COMPRESSED_OUTPUT_DIR"
COMPRESSED_FS_TYPE="$(findmnt -nro FSTYPE --target "$COMPRESSED_OUTPUT_DIR")" || fail 'could not identify the compressed output filesystem.'
[[ "$COMPRESSED_FS_TYPE" != tmpfs ]] || fail 'compressed output directory must be persistent storage, not tmpfs.'
COMPRESSED_FS_SOURCE="$(findmnt -nro SOURCE --target "$COMPRESSED_OUTPUT_DIR")" || fail 'could not identify the compressed output filesystem source.'
case "$COMPRESSED_FS_TYPE" in
  9p|drvfs|fuseblk|ntfs|ntfs3)
    command -v wslpath >/dev/null 2>&1 || fail 'wslpath is required when compressed output is on a Windows drive.'
    ;;
  *) (( compressed_output_exists )) || chmod 0755 -- "$COMPRESSED_OUTPUT_DIR" ;;
esac

# The Linux workspace needs the source capture (physical mode) and one mutable
# snapshot. Compression space is checked on its actual destination filesystem.
WORKING_COPIES=1
WORKING_SPACE_PLAN='snapshot changes (worst case)'
if [[ -z "$SOURCE_IMAGE" ]]; then
  SOURCE_ARCHIVE_FS_SOURCE="$(findmnt -nro SOURCE --target "$SOURCE_ARCHIVE_DIR")" || fail 'could not identify the source archive filesystem source.'
  [[ "$SOURCE_ARCHIVE_FS_SOURCE" == "$WORK_FS_SOURCE" ]] || fail 'source archive and working image must use the same WSL Linux filesystem for space preflight.'
  WORKING_COPIES=$((WORKING_COPIES + 1))
  WORKING_SPACE_PLAN="immutable WSL source capture + $WORKING_SPACE_PLAN"
fi
if [[ "$COMPRESSED_FS_SOURCE" == "$WORK_FS_SOURCE" ]]; then
  WORKING_COPIES=$((WORKING_COPIES + 1))
  WORKING_SPACE_PLAN="$WORKING_SPACE_PLAN + worst-case compressed image"
fi
REQUIRED_WORK_BYTES=$((INPUT_BYTES * WORKING_COPIES + 1073741824))
REQUIRED_COMPRESSED_BYTES=$((INPUT_BYTES + 1073741824))
cleanup_finished=0
while :; do
  AVAILABLE_WORK_BYTES="$(df -B1 --output=avail "$WORK_PARENT" | tail -n 1 | tr -d '[:space:]')"
  AVAILABLE_COMPRESSED_BYTES="$(df -B1 --output=avail "$COMPRESSED_OUTPUT_DIR" | tail -n 1 | tr -d '[:space:]')"
  capacity_error=''
  if (( AVAILABLE_WORK_BYTES < REQUIRED_WORK_BYTES )); then
    capacity_error="$(LC_ALL=C awk -v need="$REQUIRED_WORK_BYTES" -v have="$AVAILABLE_WORK_BYTES" 'BEGIN { printf "Insufficient workspace space: need %.1f GB (%.1f GiB); available %.1f GB (%.1f GiB).", need / 1e9, need / 1073741824, have / 1e9, have / 1073741824 }')"
  elif [[ "$COMPRESSED_FS_SOURCE" != "$WORK_FS_SOURCE" ]] && (( AVAILABLE_COMPRESSED_BYTES < REQUIRED_COMPRESSED_BYTES )); then
    capacity_error="$(LC_ALL=C awk -v need="$REQUIRED_COMPRESSED_BYTES" -v have="$AVAILABLE_COMPRESSED_BYTES" 'BEGIN { printf "Insufficient compressed-output space: need %.1f GB (%.1f GiB); available %.1f GB (%.1f GiB).", need / 1e9, need / 1073741824, have / 1e9, have / 1073741824 }')"
  fi
  [[ -n "$capacity_error" ]] || break
  (( ! cleanup_finished )) || fail "$capacity_error Image selection was closed and free space is still insufficient."
  printf '[pib-image] %s\n' "$capacity_error" >&2
  if (( VERBOSE )); then
    printf '[pib-image] Workspace budget: %s + 1 GiB; required=%s bytes, available=%s bytes.\n' "$WORKING_SPACE_PLAN" "$REQUIRED_WORK_BYTES" "$AVAILABLE_WORK_BYTES" >&2
  fi
  catalog="$COMPRESSED_OUTPUT_DIR/pib-images.rpi-imager-manifest"
  [[ -t 0 && -n "$WORKSPACE_DIR" && -f "$catalog" && -f "$SCRIPT_DIR/delete-pib-image.py" ]] || fail "$capacity_error No interactive image catalog is available for cleanup."
  printf '[pib-image] Select an image set to free space, or press Enter without a selection to stop.\n' >&2
  cleanup_args=("$catalog" "$WORKSPACE_DIR")
  if (( VERBOSE )); then cleanup_args+=(--verbose); fi
  if python3 "$SCRIPT_DIR/delete-pib-image.py" "${cleanup_args[@]}"; then
    :
  else
    cleanup_status=$?
    if (( cleanup_status == 3 )); then
      cleanup_finished=1
    else
      fail "image cleanup failed (exit $cleanup_status); review its diagnostics above before retrying."
    fi
  fi
done
say "Workspace preflight: filesystem=$WORK_FS_TYPE available=$AVAILABLE_WORK_BYTES required=$REQUIRED_WORK_BYTES root=$WORK_PARENT."
if [[ "$COMPRESSED_FS_SOURCE" != "$WORK_FS_SOURCE" ]]; then
  say "Compressed-output preflight: filesystem=$COMPRESSED_FS_TYPE available=$AVAILABLE_COMPRESSED_BYTES required=$REQUIRED_COMPRESSED_BYTES destination=$COMPRESSED_OUTPUT_DIR."
fi

if [[ -z "$IMAGE_NAME" ]]; then
  IMAGE_NAME="pib-template-$(date -u +%Y%m%dT%H%M%SZ)"
fi
[[ "$IMAGE_NAME" != *..* ]] || fail '--name cannot contain consecutive dots.'
RAW_IMAGE="$SOURCE_ARCHIVE_DIR/$IMAGE_NAME-source.img"
if [[ -n "$SOURCE_IMAGE" ]]; then RAW_IMAGE="$SOURCE_IMAGE"; fi
if [[ -z "$SOURCE_IMAGE" ]]; then RAW_CAPTURE_PART="$RAW_IMAGE.part"; fi
REPORT="$OUTPUT_DIR/$IMAGE_NAME-report.txt"
FINAL_COMPRESSED_IMAGE="$COMPRESSED_OUTPUT_DIR/$IMAGE_NAME.img.zst"
FINAL_MANIFEST="$COMPRESSED_OUTPUT_DIR/$IMAGE_NAME.rpi-imager-manifest"
ARTIFACTS=("$FINAL_COMPRESSED_IMAGE" "$FINAL_COMPRESSED_IMAGE.part" "$FINAL_MANIFEST" "$FINAL_MANIFEST.part" "$REPORT")
if [[ -z "$SOURCE_IMAGE" ]]; then ARTIFACTS+=("$RAW_IMAGE" "$RAW_CAPTURE_PART" "$RAW_IMAGE.capture-report"); fi
for artifact in "${ARTIFACTS[@]}"; do
  [[ ! -e "$artifact" && ! -L "$artifact" ]] || fail "refusing to overwrite existing artifact: $artifact"
done
[[ "$RAW_IMAGE" != "$REPORT" ]] || fail 'source image path conflicts with the build report.'
[[ "$RAW_IMAGE" != "$FINAL_COMPRESSED_IMAGE" && "$RAW_IMAGE" != "$FINAL_COMPRESSED_IMAGE.part" ]] || fail 'source image path conflicts with the compressed output image.'

say 'Selected source (the script will only read this input):'
say "  $DEVICE_INFO"
say "  bytes=$INPUT_BYTES"
touch -- "$REPORT"
chmod 0600 -- "$REPORT"
exec > >(tee -a "$REPORT") 2>&1
say "Preflight completed: elapsed_seconds=$((SECONDS - SCRIPT_STARTED))."
CURRENT_STAGE='build setup and capture'
STAGE_STARTED=$SECONDS

cleanup_runtime() {
  local status=$?
  local build_status=$status
  local cleanup_failed=0
  local cleanup_warning=0
  local mounts_remain=0
  trap - ERR
  set +e
  if (( status == 0 )); then
    say "Stage completed: $CURRENT_STAGE elapsed_seconds=$((SECONDS - STAGE_STARTED))."
  else
    progress "Stage failed: $CURRENT_STAGE elapsed_seconds=$((SECONDS - STAGE_STARTED))."
  fi
  if [[ -n "$BOOT_MOUNT" ]] && mountpoint -q -- "$BOOT_MOUNT"; then
    for zero_file in "${FAT_ZERO_FILES[@]}"; do
      if [[ -e "$zero_file" || -L "$zero_file" ]] && ! rm -f -- "$zero_file"; then
        warning "could not remove temporary FAT zero-fill file $zero_file."
        cleanup_warning=1
      fi
    done
    if ! sync "$BOOT_MOUNT"; then
      warning "could not sync copied boot partition at $BOOT_MOUNT before unmount."
      cleanup_warning=1
    fi
  fi
  if [[ -n "$BOOT_MOUNT" ]] && mountpoint -q -- "$BOOT_MOUNT"; then
    umount -- "$BOOT_MOUNT" || cleanup_failed=1
  fi
  if [[ -n "$ROOT_MOUNT" ]] && mountpoint -q -- "$ROOT_MOUNT"; then
    umount -- "$ROOT_MOUNT" || cleanup_failed=1
  fi
  if [[ -n "$BOOT_MOUNT" ]] && mountpoint -q -- "$BOOT_MOUNT"; then
    mounts_remain=1
    warning "copied boot partition is still mounted at $BOOT_MOUNT; preserving mountpoint directory."
  fi
  if [[ -n "$ROOT_MOUNT" ]] && mountpoint -q -- "$ROOT_MOUNT"; then
    mounts_remain=1
    warning "copied root partition is still mounted at $ROOT_MOUNT; preserving mountpoint directory."
  fi
  if (( ! mounts_remain )); then
    for loop in "$LOOP_BOOT" "$LOOP_ROOT"; do
      if [[ -n "$loop" ]] && ! losetup --detach "$loop"; then
        warning "could not detach loop device $loop."
        cleanup_failed=1
      fi
    done
    if [[ -n "$SNAPSHOT_NAME" ]]; then
      for mapper in "${SNAPSHOT_NAME}p1" "${SNAPSHOT_NAME}p2" "${SNAPSHOT_NAME}1" "${SNAPSHOT_NAME}2" "$SNAPSHOT_NAME"; do
        if dmsetup info "$mapper" >/dev/null 2>&1; then
          if ! dmsetup remove --retry "$mapper"; then
            warning "could not remove device-mapper target $mapper."
            cleanup_failed=1
          fi
        fi
      done
    fi
    if (( ! cleanup_failed )); then
      for loop in "$COW_LOOP" "$SOURCE_LOOP"; do
        if [[ -n "$loop" ]] && ! losetup --detach "$loop"; then
          warning "could not detach loop device $loop."
          cleanup_failed=1
        fi
      done
    fi
  fi
  if (( ! mounts_remain )) && [[ -n "$MOUNT_BASE" && "$MOUNT_BASE" == /tmp/pib-image-build.* ]]; then
    if ! rm -rf --one-file-system -- "$MOUNT_BASE"; then
      warning "could not remove temporary mount directory $MOUNT_BASE."
      cleanup_failed=1
    fi
  fi
  if [[ -n "$WORK_BASE" && "$WORK_BASE" == "$WORK_PARENT"/pib-image-work.* ]]; then
    if (( status == 0 && ! mounts_remain && ! cleanup_failed && ! cleanup_warning )); then
      if ! rm -rf --one-file-system -- "$WORK_BASE"; then
        warning "could not remove successful-build working directory $WORK_BASE."
        cleanup_failed=1
      fi
    else
      progress "Preserving staged working files for diagnosis at $WORK_BASE."
    fi
  fi
  if (( cleanup_failed )); then
    warning 'one or more temporary mounts, devices, or work directories could not be cleaned up; inspect the warnings above before another build.'
    (( status != 0 )) || status=1
  fi
  if (( cleanup_warning )); then
    warning 'cleanup could not remove or sync all temporary boot-partition files.'
    (( status != 0 )) || status=1
  fi
  if (( status == 0 )); then
    progress 'Build complete.'
    say "Source capture: $RAW_IMAGE (bytes=$RAW_BYTES sha256=$RAW_SHA256 hash_status=$RAW_HASH_STATUS)"
    if [[ -z "$SOURCE_IMAGE" ]]; then
      say 'The immutable source capture is stored only in the WSL Linux filesystem.'
    fi
    say "Prepared image stream: bytes=$SHRUNK_BYTES sha256=$SHRUNK_SHA256; decompress the .img.zst to recover a raw image."
    say "Compressed image: $FINAL_COMPRESSED_IMAGE (bytes=$COMPRESSED_BYTES sha256=$COMPRESSED_SHA256)"
    say "Raspberry Pi Imager manifest: $FINAL_MANIFEST"
    say "Shared Raspberry Pi Imager catalog: $CATALOG"
    say "Filesystem bytes: used=$IMAGE_DATA_BYTES free=$IMAGE_FS_FREE_BYTES available=$IMAGE_FS_AVAILABLE_BYTES"
    if (( ! COMPACT_TEMPLATE_SELECTED )); then
      say 'Offline template retained Docker/containerd state and caches. Retained application data was not audited for secrets.'
    else
      say 'Compact template removed Docker/containerd images, containers, caches, and volumes.'
    fi
    say 'Sanitation preserved the existing pib password hash and deployment configuration.'
    if [[ -n "$COMPRESSED_WINDOWS_PATH" ]]; then
      say 'The compressed image and shared catalog are in a Windows-accessible directory; load the shared catalog in Raspberry Pi Imager.'
    else
      say 'On the tested workstation, Windows Imager 2.0.12 could not read images through WSL UNC; use --compressed-output-dir to publish directly to a Windows drive.'
    fi
  elif (( build_status == 0 )); then
    warning 'image artifacts were created, but final cleanup failed. Review the warnings above; working files are preserved when possible.'
  else
    if [[ -n "$COMPRESSED_PART" && -e "$COMPRESSED_PART" ]]; then
      rm -f -- "$COMPRESSED_PART" || warning "could not remove incomplete compression output: $COMPRESSED_PART"
    fi
    progress "Build stopped during: $CURRENT_STAGE (exit $status). Source captures and completed artifacts were retained for recovery; inspect the report before using output."
  fi
  say "Total build elapsed_seconds=$((SECONDS - SCRIPT_STARTED))."
  trap - EXIT
  exit "$status"
}
trap cleanup_runtime EXIT

WORK_BASE_PREFIX="$WORK_PARENT/pib-image-work"
WORK_BASE="$(mktemp -d "$WORK_BASE_PREFIX.XXXXXX")"
WORK_BASE="$(realpath -e -- "$WORK_BASE")"
WORK_IMAGE="$WORK_BASE/changes.img"

say "Build started: $(date -u +%FT%TZ)"
say "Source: $DEVICE_INFO"
say "WSL output directory: $OUTPUT_DIR"
say "Compressed output directory: $COMPRESSED_OUTPUT_DIR ($COMPRESSED_FS_TYPE)"
say "WSL working directory: $WORK_BASE ($WORK_FS_TYPE)"
say 'The selected input is read only. Image changes are written to a device-mapper snapshot.'

PISHRINK_ADAPTER="$WORK_BASE/pishrink-snapshot.sh"
python3 "$SCRIPT_DIR/prepare-pishrink-snapshot.py" "$(command -v "$PISHRINK")" "$PISHRINK_ADAPTER" || fail 'unsupported PiShrink version for snapshot mode.'
begin_stage 'raw capture and snapshot preparation'
if [[ -n "$SOURCE_IMAGE" ]]; then
  RAW_BYTES="$(stat -c '%s' -- "$RAW_IMAGE")"
  SOURCE_REPORT="$RAW_IMAGE.capture-report"
  RAW_SHA256=unknown
  RAW_HASH_STATUS=unavailable
  if [[ -f "$SOURCE_REPORT" && ! -L "$SOURCE_REPORT" ]]; then
    mapfile -t report_hashes < <(sed -n 's/^sha256=//p' "$SOURCE_REPORT")
    mapfile -t report_sizes < <(sed -n 's/^bytes=//p' "$SOURCE_REPORT")
    (( ${#report_hashes[@]} == 1 && ${#report_sizes[@]} == 1 )) || fail 'source capture report must contain exactly one sha256 and bytes entry.'
    [[ "${report_hashes[0]}" =~ ^[0-9a-f]{64}$ && "${report_sizes[0]}" == "$RAW_BYTES" ]] || fail 'source capture report hash or size is invalid.'
    RAW_SHA256="${report_hashes[0]}"
    RAW_HASH_STATUS=recorded_unverified
    say "Source SHA-256 from $SOURCE_REPORT (not verified in this run): $RAW_SHA256"
  else
    (( ! VERIFY_SOURCE )) || fail "--verify-source requires a source capture report: $SOURCE_REPORT"
    say 'No source capture report found; source SHA-256 is unknown and was not verified.'
  fi
  if (( VERIFY_SOURCE )); then
    say "Verifying source SHA-256 against $SOURCE_REPORT: $RAW_IMAGE"
    measured_sha256="$(sha256sum -- "$RAW_IMAGE" | awk '{print $1}')"
    [[ "$measured_sha256" == "$RAW_SHA256" ]] || fail 'source SHA-256 does not match its capture report.'
    RAW_HASH_STATUS=verified
    say 'Source SHA-256 verified against capture report.'
  fi
else
  say "Capturing the card to a temporary file: $RAW_CAPTURE_PART"
  RAW_CAPTURE_LOCK="$RAW_CAPTURE_PART.lock"
  exec {RAW_CAPTURE_LOCK_FD}>"$RAW_CAPTURE_LOCK"
  flock -n "$RAW_CAPTURE_LOCK_FD" || fail 'another process is capturing or resuming this image.'
  progress "Reading full card capacity: $(LC_ALL=C awk -v bytes="$INPUT_BYTES" 'BEGIN { printf "%.0f bytes (%.0f GB, %.0f GiB)", bytes, bytes / 1000000000, bytes / 1073741824 }')."
  RAW_SHA256="$(dd if="$DEVICE" bs=4M iflag=fullblock status=progress | tee -- "$RAW_CAPTURE_PART" | sha256sum | awk '{print $1}')"
  RAW_HASH_STATUS=computed_during_capture
  sync -- "$RAW_CAPTURE_PART"
  RAW_BYTES="$(stat -c '%s' -- "$RAW_CAPTURE_PART")"
fi
(( RAW_BYTES == INPUT_BYTES )) || fail "source size mismatch: expected $INPUT_BYTES bytes, got $RAW_BYTES."
if [[ -z "$SOURCE_IMAGE" ]]; then
  mv -- "$RAW_CAPTURE_PART" "$RAW_IMAGE"
  chmod 0600 -- "$RAW_IMAGE"
  ( set -o noclobber; printf 'bytes=%s\nsha256=%s\n' "$RAW_BYTES" "$RAW_SHA256" > "$RAW_IMAGE.capture-report" ) || fail 'could not create source capture report without overwriting an existing file.'
  chmod 0600 -- "$RAW_IMAGE.capture-report"
  say "Recorded source capture SHA-256 in $RAW_IMAGE.capture-report."
  flock -u "$RAW_CAPTURE_LOCK_FD"
fi
say "Immutable source capture: bytes=$RAW_BYTES sha256=$RAW_SHA256 hash_status=$RAW_HASH_STATUS"
(( RAW_BYTES % 512 == 0 )) || fail 'source image size must be a multiple of 512 bytes.'
SOURCE_LOOP="$(losetup --find --show --read-only "$RAW_IMAGE")" || fail 'could not attach source image read-only.'
truncate -s "$((RAW_BYTES + 1073741824))" "$WORK_IMAGE"
COW_LOOP="$(losetup --find --show "$WORK_IMAGE")" || fail 'could not attach snapshot changes file.'
SNAPSHOT_NAME="pib-image-$(basename "$WORK_BASE")"
dmsetup create "$SNAPSHOT_NAME" --table "0 $((RAW_BYTES / 512)) snapshot $SOURCE_LOOP $COW_LOOP P 8" || fail 'could not create snapshot.'
SNAPSHOT_DEV="/dev/mapper/$SNAPSHOT_NAME"
begin_stage 'image layout validation and sanitization'
MOUNT_BASE="$(mktemp -d /tmp/pib-image-build.XXXXXX)"
ROOT_MOUNT="$MOUNT_BASE/root"
BOOT_MOUNT="$MOUNT_BASE/boot"
mkdir -p -- "$ROOT_MOUNT" "$BOOT_MOUNT"
[[ "$(blkid -o value -s PTTYPE "$SNAPSHOT_DEV")" == dos ]] || fail 'expected an MBR/DOS partition table.'
attach_snapshot_partitions
[[ "$(blkid -o value -s TYPE "$LOOP_BOOT")" == vfat ]] || fail 'partition 1 is not FAT/vfat.'
[[ "$(blkid -o value -s TYPE "$LOOP_ROOT")" == ext4 ]] || fail 'partition 2 is not ext4.'

mount -o rw "$LOOP_ROOT" "$ROOT_MOUNT"
mount -o rw "$LOOP_BOOT" "$BOOT_MOUNT"
[[ -f "$ROOT_MOUNT/etc/os-release" && -f "$ROOT_MOUNT/etc/passwd" ]] || fail 'root partition does not look like a Linux root filesystem.'
grep -Eq '^VERSION_CODENAME=trixie$' "$ROOT_MOUNT/etc/os-release" || fail 'image is not identified as Debian Trixie / Raspberry Pi OS Trixie.'
OS_VERSION="$(sed -n 's/^PRETTY_NAME=//p' "$ROOT_MOUNT/etc/os-release" | head -n 1 | sed 's/^"//; s/"$//')"
[[ -n "$OS_VERSION" ]] || OS_VERSION='unknown'
[[ -f "$ROOT_MOUNT/etc/rpi-issue" ]] || fail 'Raspberry Pi OS marker /etc/rpi-issue is missing.'
[[ "$(file -b "$ROOT_MOUNT/usr/bin/bash")" == *'ARM aarch64'* ]] || fail 'image root is not a 64-bit ARM/aarch64 system.'
[[ -x "$ROOT_MOUNT/usr/bin/cloud-init" ]] || fail 'cloud-init is not installed in the image.'
[[ -f "$ROOT_MOUNT/etc/cloud/cloud.cfg.d/99_raspberry-pi.cfg" ]] || fail 'Raspberry Pi cloud-init datasource configuration is missing.'
[[ -f "$ROOT_MOUNT/usr/lib/python3/dist-packages/cloudinit/config/cc_raspberry_pi.py" ]] || fail 'Raspberry Pi cloud-init integration module is missing.'
[[ -f "$ROOT_MOUNT/home/pib/app" || -d "$ROOT_MOUNT/home/pib/app" ]] || fail 'expected installed PIB application path /home/pib/app is missing.'
[[ -f "$BOOT_MOUNT/cmdline.txt" && -f "$BOOT_MOUNT/config.txt" ]] || fail 'boot partition is missing cmdline.txt or config.txt.'
RPI_CLOUD_CONFIG="$ROOT_MOUNT/etc/cloud/cloud.cfg.d/99_raspberry-pi.cfg"
grep -Eq '^[[:space:]]*datasource_list:.*NoCloud([,[:space:]]|$)' "$RPI_CLOUD_CONFIG" || fail 'Raspberry Pi cloud-init configuration does not enable the NoCloud datasource.'
grep -Eq '^[[:space:]]+NoCloud:[[:space:]]*$' "$RPI_CLOUD_CONFIG" || fail 'Raspberry Pi cloud-init NoCloud configuration is missing.'
grep -Eq '^[[:space:]]+seedfrom:[[:space:]]*file:///boot/firmware([[:space:]]|$)' "$RPI_CLOUD_CONFIG" || fail 'Raspberry Pi NoCloud seed path is not /boot/firmware.'

VARIANT_FILE="$ROOT_MOUNT/etc/pib_hardware_variant"
[[ -f "$VARIANT_FILE" ]] || fail 'required /etc/pib_hardware_variant is missing from the image root. This pipeline prepares an installed PIB image, not a generic Raspberry Pi OS card; use a card with PIB installed before preparing its Imager entry.'
PIB_VARIANT="$(tr -d '[:space:]' < "$VARIANT_FILE")"
case "$PIB_VARIANT" in
  pib4edu|pib4advanced|pib5edu|pib5advanced|pib5museum) ;;
  *) fail "unsupported PIB hardware variant '$PIB_VARIANT' in $VARIANT_FILE. Supported values: pib4edu, pib4advanced, pib5edu, pib5advanced, pib5museum. Check the installed PIB configuration before preparing this image." ;;
esac
say "Detected installed PIB variant $PIB_VARIANT."
BACKEND_VERSION="$(repo_version "$ROOT_MOUNT/home/pib/app/pib-backend")"
CEREBRA_VERSION="$(repo_version "$ROOT_MOUNT/home/pib/app/cerebra")"
read -r BACKEND_COMMIT BACKEND_MODIFIED < <(repo_state "$ROOT_MOUNT/home/pib/app/pib-backend"; printf '\n')
read -r CEREBRA_COMMIT CEREBRA_MODIFIED < <(repo_state "$ROOT_MOUNT/home/pib/app/cerebra"; printf '\n')
say "Detected installed software versions: pib-backend=$BACKEND_VERSION cerebra=$CEREBRA_VERSION"
say "Repository HEAD and modifications: pib-backend=$BACKEND_COMMIT modified=$BACKEND_MODIFIED; cerebra=$CEREBRA_COMMIT modified=$CEREBRA_MODIFIED"
say "Detected operating system: $OS_VERSION"

if (( ! COMPACT_TEMPLATE_SELECTED )); then
  begin_stage 'offline template sanitation'
  say 'Running offline template cleanup against the copied root filesystem; Docker/containerd state and models are retained.'
else
  begin_stage 'compact template sanitation, including Docker reset'
  say 'Running compact template cleanup against the copied root filesystem.'
fi
CLEANUP_LOG="$WORK_BASE/cleanup-pib.log"
if (( VERBOSE )); then
  bash "$SCRIPT_DIR/cleanup-pib.sh" --root "$ROOT_MOUNT" --template-offline --apply
elif bash "$SCRIPT_DIR/cleanup-pib.sh" --root "$ROOT_MOUNT" --template-offline --apply >"$CLEANUP_LOG" 2>&1; then
  cat "$CLEANUP_LOG" >> "$REPORT"
else
  cleanup_status=$?
  cat "$CLEANUP_LOG" >> "$REPORT"
  cleanup_errors="$(grep -E 'ERROR:|WARNING:' "$CLEANUP_LOG" || true)"
  if [[ -n "$cleanup_errors" ]]; then
    printf '%s\n' "$cleanup_errors" >&2
  else
    cat "$CLEANUP_LOG" >&2
  fi
  fail "template sanitation failed with exit code $cleanup_status; full utility output is saved in $REPORT."
fi

if (( COMPACT_TEMPLATE_SELECTED )); then
  begin_stage 'compact cleanup'
  bash "$SCRIPT_DIR/cleanup-pib-compact.sh" --root "$ROOT_MOUNT" --apply ||
    fail 'Compact cleanup failed.'
fi

say 'Removing stale first-boot customization and PIB bootstrap files from the copied boot partition.'
for boot_file in user-data meta-data network-config vendor-data firstrun.sh; do
  if [[ -e "$BOOT_MOUNT/$boot_file" || -L "$BOOT_MOUNT/$boot_file" ]]; then
    rm -f -- "$BOOT_MOUNT/$boot_file"
    say "Removed boot/$boot_file"
  fi
done
for boot_path in pib-setup .pib-firstboot-pending .pib-firstboot-consumed; do
  if [[ -e "$BOOT_MOUNT/$boot_path" || -L "$BOOT_MOUNT/$boot_path" ]]; then
    rm -rf --one-file-system -- "$BOOT_MOUNT/$boot_path"
    say "Removed boot/$boot_path"
  fi
done
[[ -f "$BOOT_MOUNT/cmdline.txt" ]] || fail 'cmdline.txt was unexpectedly removed.'
grep -Eq '^[[:space:]]*datasource_list:.*NoCloud([,[:space:]]|$)' "$RPI_CLOUD_CONFIG" || fail 'NoCloud datasource configuration was lost during cleanup.'
grep -Eq '^[[:space:]]+seedfrom:[[:space:]]*file:///boot/firmware([[:space:]]|$)' "$RPI_CLOUD_CONFIG" || fail 'NoCloud seed path changed during cleanup.'

# Clear deleted FAT file contents from unallocated clusters so Imager seed data
# is not recoverable from free space in the final image.
begin_stage 'zeroing free FAT clusters'
say 'Zero-filling free space on the copied FAT boot partition.'
FAT_DD_ERROR="$MOUNT_BASE/fat-zero-fill.err"
FAT_ZERO_TOKEN="${BASHPID}-${RANDOM}-${RANDOM}"
zero_index=0
while (( zero_index < 1024 )); do
  FAT_ZERO_FILE="$BOOT_MOUNT/.pib-image-zero-fill-$FAT_ZERO_TOKEN-$zero_index"
  [[ ! -e "$FAT_ZERO_FILE" && ! -L "$FAT_ZERO_FILE" ]] || fail "temporary FAT zero-fill name already exists: $FAT_ZERO_FILE"
  FAT_ZERO_FILES+=("$FAT_ZERO_FILE")
  if LC_ALL=C dd if=/dev/zero of="$FAT_ZERO_FILE" bs=4M status=none conv=fsync 2>"$FAT_DD_ERROR"; then
    zero_index=$((zero_index + 1))
    continue
  elif grep -qi 'No space left on device' "$FAT_DD_ERROR"; then
    break
  elif grep -qi 'File too large' "$FAT_DD_ERROR"; then
    zero_index=$((zero_index + 1))
    continue
  else
    cat "$FAT_DD_ERROR" >&2
    rm -f -- "$FAT_ZERO_FILE"
    fail 'could not zero free clusters on the FAT boot partition.'
  fi
done
(( zero_index < 1024 )) || fail 'FAT free-space zeroing exceeded the 1024-file safety limit.'
sync "$BOOT_MOUNT"
for FAT_ZERO_FILE in "${FAT_ZERO_FILES[@]}"; do
  rm -f -- "$FAT_ZERO_FILE"
done
FAT_ZERO_FILES=()
rm -f -- "$FAT_DD_ERROR"
sync "$BOOT_MOUNT"

umount -- "$BOOT_MOUNT"
BOOT_MOUNT=""
umount -- "$ROOT_MOUNT"
ROOT_MOUNT=""

detach_snapshot_partitions

begin_stage 'PiShrink'
say 'Shrinking the snapshot with a checked PiShrink adapter; free ext4 blocks are zero-filled and first-boot root expansion is retained.'
PISHRINK_SIZE_FILE="$WORK_BASE/shrunk-size"
printf '%s\n' "$RAW_BYTES" > "$PISHRINK_SIZE_FILE"
PIB_PISHRINK_SIZE_FILE="$PISHRINK_SIZE_FILE" bash "$PISHRINK_ADAPTER" -n "$SNAPSHOT_DEV"
SHRUNK_BYTES="$(cat "$PISHRINK_SIZE_FILE")"
[[ "$SHRUNK_BYTES" =~ ^[0-9]+$ ]] && (( SHRUNK_BYTES > 0 && SHRUNK_BYTES <= RAW_BYTES )) || fail 'invalid shrunk image length.'
SNAPSHOT_STATUS="$(dmsetup status "$SNAPSHOT_NAME")" || fail "could not read device-mapper snapshot status for $SNAPSHOT_NAME."
[[ "$SNAPSHOT_STATUS" != *Invalid* ]] || fail 'snapshot overflowed during shrinking.'

begin_stage 'measuring used filesystem space'
say 'Measuring allocated filesystem usage in the shrunk image; this excludes unallocated filesystem space.'
attach_snapshot_partitions
ROOT_MOUNT="$MOUNT_BASE/root"
BOOT_MOUNT="$MOUNT_BASE/boot"
mkdir -p -- "$ROOT_MOUNT" "$BOOT_MOUNT"
mount -o ro,noload "$LOOP_ROOT" "$ROOT_MOUNT"
mount -o ro "$LOOP_BOOT" "$BOOT_MOUNT"
read -r ROOT_SIZE_BYTES ROOT_USED_BYTES ROOT_AVAIL_BYTES < <(df -B1 --output=size,used,avail "$ROOT_MOUNT" | tail -n 1)
read -r BOOT_SIZE_BYTES BOOT_USED_BYTES BOOT_AVAIL_BYTES < <(df -B1 --output=size,used,avail "$BOOT_MOUNT" | tail -n 1)
for filesystem_bytes in "$ROOT_SIZE_BYTES" "$ROOT_USED_BYTES" "$ROOT_AVAIL_BYTES" "$BOOT_SIZE_BYTES" "$BOOT_USED_BYTES" "$BOOT_AVAIL_BYTES"; do
  [[ "$filesystem_bytes" =~ ^[0-9]+$ ]] || fail 'could not read size, used, and available filesystem bytes from the shrunk image.'
done
ROOT_FREE_BYTES=$((ROOT_SIZE_BYTES - ROOT_USED_BYTES))
BOOT_FREE_BYTES=$((BOOT_SIZE_BYTES - BOOT_USED_BYTES))
IMAGE_DATA_BYTES=$((ROOT_USED_BYTES + BOOT_USED_BYTES))
IMAGE_FS_FREE_BYTES=$((ROOT_FREE_BYTES + BOOT_FREE_BYTES))
IMAGE_FS_AVAILABLE_BYTES=$((ROOT_AVAIL_BYTES + BOOT_AVAIL_BYTES))
say "Image filesystem bytes: root size=$ROOT_SIZE_BYTES used=$ROOT_USED_BYTES free=$ROOT_FREE_BYTES available=$ROOT_AVAIL_BYTES; boot size=$BOOT_SIZE_BYTES used=$BOOT_USED_BYTES free=$BOOT_FREE_BYTES available=$BOOT_AVAIL_BYTES; total used=$IMAGE_DATA_BYTES free=$IMAGE_FS_FREE_BYTES available=$IMAGE_FS_AVAILABLE_BYTES. 'Free' is size-used; 'available' is df's non-root availability and excludes ext4-reserved blocks."
umount -- "$BOOT_MOUNT"
BOOT_MOUNT=""
umount -- "$ROOT_MOUNT"
ROOT_MOUNT=""
detach_snapshot_partitions

begin_stage 'Zstandard compression and streaming hashes'
COMPRESSED_CANDIDATE="$FINAL_COMPRESSED_IMAGE.part"
[[ ! -e "$COMPRESSED_CANDIDATE" ]] || fail "refusing to overwrite partial compression output: $COMPRESSED_CANDIDATE"
COMPRESSED_PART="$COMPRESSED_CANDIDATE"
RAW_HASH_FILE="$WORK_BASE/raw-stream.sha256"
COMPRESSED_HASH_FILE="$WORK_BASE/compressed-stream.sha256"
compress_image_stream() {
  if (( SEEKABLE_ZSTD )); then
    t2sz -r -l 3 -s 8M -T "$(nproc)" -o - -
  else
    zstd -T0 -3 -c
  fi
}
say 'Streaming the shrunk snapshot through compression and calculating both hashes.'
dd if="$SNAPSHOT_DEV" bs=4M iflag=count_bytes count="$SHRUNK_BYTES" status=progress |
  python3 "$SCRIPT_DIR/hash-image-stream.py" "$RAW_HASH_FILE" "$SHRUNK_BYTES" |
  compress_image_stream |
  python3 "$SCRIPT_DIR/hash-image-stream.py" "$COMPRESSED_HASH_FILE" > "$COMPRESSED_PART"
SHRUNK_SHA256="$(cat "$RAW_HASH_FILE")"
COMPRESSED_SHA256="$(cat "$COMPRESSED_HASH_FILE")"
COMPRESSED_BYTES="$(stat -c '%s' -- "$COMPRESSED_PART")"
if (( VERIFY_ARCHIVE )); then
  zstd_help="$(zstd -H 2>&1 || true)"
  if [[ "$zstd_help" == *'--progress'* || "$zstd_help" == *'--[no-]progress'* ]]; then
    progress "Verifying Zstandard archive: compressed_bytes=$COMPRESSED_BYTES; the zstd progress below reports decoded image bytes."
    zstd --progress -t -- "$COMPRESSED_PART"
  else
    progress "Verifying Zstandard archive: compressed_bytes=$COMPRESSED_BYTES; expected decoded_image_bytes=$SHRUNK_BYTES. Installed zstd does not support --progress."
    zstd -t -- "$COMPRESSED_PART"
  fi
  progress "Zstandard archive verification passed: compressed_bytes=$COMPRESSED_BYTES decoded_image_bytes=$SHRUNK_BYTES."
else
  say 'Compressed stream validation skipped; use --verify-archive to run zstd -t.'
fi
mv -- "$COMPRESSED_PART" "$FINAL_COMPRESSED_IMAGE"
COMPRESSED_PART=""
COMPRESSED_WINDOWS_PATH=""
case "$COMPRESSED_FS_TYPE" in
  9p|drvfs|fuseblk|ntfs|ntfs3)
    COMPRESSED_WINDOWS_PATH="$(wslpath -w "$FINAL_COMPRESSED_IMAGE")" || fail 'could not convert compressed image path to Windows format.'
    ;;
  *) chmod 0644 -- "$FINAL_COMPRESSED_IMAGE" ;;
esac
sync
COMPRESSED_DISPLAY_PATH="${COMPRESSED_WINDOWS_PATH:-$FINAL_COMPRESSED_IMAGE}"
COMPRESSED_DISPLAY_SIZE="$(LC_ALL=C awk -v bytes="$COMPRESSED_BYTES" 'BEGIN { printf "%.1f GB, %.1f GiB", bytes / 1e9, bytes / 1073741824 }')"
progress "Compressed image: $COMPRESSED_DISPLAY_PATH ($COMPRESSED_DISPLAY_SIZE)."

begin_stage 'Raspberry Pi Imager manifest generation'
if (( ! COMMENT_PROVIDED && ! SKIP_COMMENT )) && [[ -t 0 ]]; then
  printf 'Optional image comment (press Enter to skip): ' >&2
  IFS= read -r OPERATOR_COMMENT || OPERATOR_COMMENT=""
  OPERATOR_COMMENT="${OPERATOR_COMMENT%$'\r'}"
fi
if [[ -n "$OPERATOR_COMMENT" ]]; then
  say "Operator comment: $OPERATOR_COMMENT"
else
  say 'Operator comment: (none)'
fi
say "Generating a local Imager 2.x manifest for $FINAL_COMPRESSED_IMAGE."
MANIFEST_PART="$FINAL_MANIFEST.part"
MANIFEST_EXTRA_ARGS=()
if [[ -n "$COMPRESSED_WINDOWS_PATH" ]]; then
  MANIFEST_EXTRA_ARGS+=(--windows-image-path "$COMPRESSED_WINDOWS_PATH")
fi
python3 "$SCRIPT_DIR/create-pib-imager-manifest.py" \
  --image "$FINAL_COMPRESSED_IMAGE" \
  --output "$MANIFEST_PART" \
  --distro "$IMAGER_DISTRO" \
  "${MANIFEST_EXTRA_ARGS[@]}" \
  --variant "$PIB_VARIANT" \
  --backend-version "$BACKEND_VERSION" \
  --cerebra-version "$CEREBRA_VERSION" \
  --backend-commit "$BACKEND_COMMIT" \
  --backend-modified "$BACKEND_MODIFIED" \
  --cerebra-commit "$CEREBRA_COMMIT" \
  --cerebra-modified "$CEREBRA_MODIFIED" \
  --os-version "$OS_VERSION" \
  "--comment=$OPERATOR_COMMENT" \
  --raw-size "$SHRUNK_BYTES" \
  --raw-sha256 "$SHRUNK_SHA256" \
  --compressed-size "$COMPRESSED_BYTES" \
  --compressed-sha256 "$COMPRESSED_SHA256"
if [[ -z "$COMPRESSED_WINDOWS_PATH" ]]; then chmod 0644 -- "$MANIFEST_PART"; fi
mv -- "$MANIFEST_PART" "$FINAL_MANIFEST"
CATALOG="$COMPRESSED_OUTPUT_DIR/pib-images.rpi-imager-manifest"
flock "$COMPRESSED_OUTPUT_DIR/.pib-imager-catalog.lock" python3 "$SCRIPT_DIR/update-pib-imager-catalog.py" "$CATALOG" "$FINAL_MANIFEST" || fail 'could not update the shared Imager catalog.'
if [[ -z "$COMPRESSED_WINDOWS_PATH" ]]; then chmod 0644 -- "$CATALOG"; fi
sync
MANIFEST_DISPLAY_PATH="$FINAL_MANIFEST"
if [[ -n "$COMPRESSED_WINDOWS_PATH" ]]; then
  MANIFEST_DISPLAY_PATH="$(wslpath -w "$FINAL_MANIFEST")" || fail 'could not convert manifest path to Windows format.'
fi
progress "Imager manifest: $MANIFEST_DISPLAY_PATH"
