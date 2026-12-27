#!/usr/bin/env bash
set -Eeuo pipefail

fail() { printf '[pib-compact] ERROR: %s
' "$*" >&2; exit 2; }
say() { printf '[pib-compact] %s
' "$*"; }
usage() { echo 'Usage: cleanup-pib-compact.sh --root MOUNTED_ROOT [--apply]'; }
ROOT=""
apply=0
while (($#)); do
  case "$1" in
    --root) (($# >= 2)) || fail '--root requires a path.'; ROOT="$2"; shift 2 ;;
    --apply) apply=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Unknown option: $1" ;;
  esac
done
[[ -n "$ROOT" && -d "$ROOT" ]] || fail 'A mounted image root is required.'
ROOT="$(realpath -e -- "$ROOT")"
[[ "$ROOT" != / && -f "$ROOT/etc/os-release" && -d "$ROOT/usr" && -d "$ROOT/var" ]] ||
  fail 'Expected a copied Linux root, never the running root.'
(( ! apply || EUID == 0 )) || fail 'Run with sudo to apply cleanup.'
rooted() { printf '%s%s' "$ROOT" "$1"; }
compact_paths=()
  docker_root="$(rooted /var/lib/docker)"
  containerd_root="$(rooted /var/lib/containerd)"
  docker_daemon_config="$(rooted /etc/docker/daemon.json)"
  if [[ -e "$docker_daemon_config" || -L "$docker_daemon_config" ]]; then
    [[ -f "$docker_daemon_config" && ! -L "$docker_daemon_config" ]] || fail 'unsupported Docker daemon configuration path.'
    python3 - "$docker_daemon_config" <<'PY' || fail 'Docker daemon.json is invalid or uses a custom data-root; refusing incomplete Docker sanitization.'
import json, sys
with open(sys.argv[1], encoding="utf-8") as stream:
    config = json.load(stream)
if config.get("data-root", "/var/lib/docker") != "/var/lib/docker":
    raise SystemExit(1)
PY
  fi
  containerd_config="$(rooted /etc/containerd/config.toml)"
  if [[ -e "$containerd_config" || -L "$containerd_config" ]]; then
    [[ -f "$containerd_config" && ! -L "$containerd_config" ]] || fail 'unsupported containerd configuration path.'
    python3 - "$containerd_config" <<'PY' || fail 'containerd config is unreadable or uses a custom root; refusing incomplete Docker sanitization.'
import re, sys
with open(sys.argv[1], encoding="utf-8") as stream:
    config = stream.read()
match = re.search(r"(?m)^\s*root\s*=\s*['\"]([^'\"]+)['\"]\s*(?:#.*)?$", config)
if match and match.group(1) != "/var/lib/containerd":
    raise SystemExit(1)
PY
  fi
  for docker_path in "$docker_root" "$containerd_root"; do
    [[ ! -L "$docker_path" ]] || fail "refusing to clean symlinked Docker storage path: $docker_path"
    if [[ -e "$docker_path" ]]; then
      resolved_path="$(realpath -e -- "$docker_path")" || fail "could not resolve Docker storage path: $docker_path"
      [[ "$resolved_path" == "$ROOT/var/lib/"* ]] || fail "Docker storage path escapes the image root: $docker_path"
    fi
  done
  apt_archive_dir="$(rooted /var/cache/apt/archives)"
  if [[ -e "$apt_archive_dir" || -L "$apt_archive_dir" ]]; then
    [[ -d "$apt_archive_dir" && ! -L "$apt_archive_dir" ]] || fail 'refusing to clean a non-directory or symlinked APT archive directory.'
    [[ "$(realpath -e -- "$apt_archive_dir")" == "$apt_archive_dir" ]] || fail 'refusing to clean an APT archive directory reached through a symlink.'
    while IFS= read -r -d '' path; do compact_paths+=("$path"); done < <(
      find "$apt_archive_dir" -maxdepth 1 -type f -name '*.deb' -print0
    )
  fi
  compact_paths+=("$(rooted /home/pib/.test-venv)" "$(rooted /home/pib/.npm)" \
    "$(rooted /home/pib/supertonic3-cache)" "$(rooted /home/pib/.cache/chromium)" \
    "$(rooted /home/pib/.cache/pip)" \
    "$(rooted /home/pib/.config/chromium/CertificateRevocation)" \
    "$(rooted /home/pib/.config/chromium/component_crx_cache)" \
    "$(rooted /home/pib/.config/chromium/extensions_crx_cache)" \
    "$(rooted /usr/local/lib/ollama/cuda_v12)" \
    "$(rooted /usr/local/lib/ollama/cuda_v13)")

hermes_home="$(rooted /home/pib/.hermes)"
if [[ -d "$hermes_home" && ! -L "$hermes_home" ]]; then
  while IFS= read -r -d '' path; do compact_paths+=("$path"); done < <(
    find "$hermes_home" -path "$hermes_home/hermes-agent" -prune -o \
      -type d \( -name cache -o -name '*_cache' -o -name '*-cache' \) -print0
  )
fi

# Validate all parent paths before removing anything.
for path in "${compact_paths[@]}" "$docker_root" "$containerd_root"; do
  parent="$(realpath -m -- "$(dirname -- "$path")")"
  [[ "$parent" == "$ROOT/"* ]] || fail "Path escapes image root: $path"
done
for path in "${compact_paths[@]}" "$docker_root" "$containerd_root"; do
  [[ -e "$path" || -L "$path" ]] || continue
  say "Remove contents or cache: $path"
done
(( apply )) || { say 'Dry run. Add --apply to remove these paths.'; exit 0; }
for path in "${compact_paths[@]}"; do
  [[ -e "$path" || -L "$path" ]] || continue
  rm -rf --one-file-system -- "$path"
done
  docker_start=$SECONDS
  docker_container_dir="$docker_root/containers"
  container_count=0
  if [[ -d "$docker_container_dir" ]]; then
    container_count="$(find "$docker_container_dir" -mindepth 1 -maxdepth 1 -type d -print | wc -l | tr -d '[:space:]')"
  fi
  say "Docker container records found: $container_count."
  if [[ -d "$docker_root" ]]; then
    say 'Removing all Docker runtime/image data and containerd data to reduce template size.'
    find "$docker_root" -mindepth 1 -maxdepth 1 -exec rm -rf --one-file-system -- {} + || fail 'could not clear Docker runtime/image data.'
    mkdir -p -- "$docker_root/containers" "$docker_root/image" "$docker_root/network" "$docker_root/volumes" || fail 'could not recreate Docker data directories.'
  fi
  if [[ -d "$containerd_root" ]]; then
    say 'Removing containerd snapshots, image layers, and runtime cache to reduce template size.'
    find "$containerd_root" -mindepth 1 -maxdepth 1 -exec rm -rf --one-file-system -- {} + || fail 'could not clear containerd runtime/image data.'
  fi
  say "Docker cleanup completed; elapsed_seconds=$((SECONDS - docker_start)). Docker/containerd binaries and configuration remain installed; cached images and container data were removed."
