#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd -P)"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TMP_ROOT"' EXIT
ROOT="$TMP_ROOT/root"
mkdir -p "$ROOT/home/pib" "$ROOT/etc/netplan" \
  "$ROOT/usr" "$ROOT/var" \
  "$ROOT/etc/NetworkManager/conf.d" "$ROOT/etc/systemd/system" \
  "$ROOT/home/pib/.hermes/hermes-agent" \
  "$ROOT/home/pib/.hermes/sessions" \
  "$ROOT/home/pib/.hermes/memories" \
  "$ROOT/home/pib/.hermes/skills/private-skill" \
  "$ROOT/home/pib/.hermes/profiles/work" \
  "$ROOT/home/pib/.hermes/mcp-tokens" \
  "$ROOT/var/lib/docker/containers/id123" \
  "$ROOT/var/lib/docker/image/overlay2/layerdb/mounts/id123" \
  "$ROOT/var/lib/docker/overlay2/layer123" \
  "$ROOT/var/lib/docker/overlay2/a1b2c3/diff" \
  "$ROOT/var/cache/apt/archives" \
  "$ROOT/var/lib/apt/lists" \
  "$ROOT/home/pib/.cache/pip" \
  "$ROOT/home/pib/.cache/pib-models" \
  "$ROOT/home/pib/.npm/_cacache" \
  "$ROOT/home/pib/.config/chromium/component_crx_cache" \
  "$ROOT/home/pib/supertonic3-cache" \
  "$ROOT/home/pib/.test-venv/bin" \
  "$ROOT/usr/local/lib/ollama/cuda_v13" \
  "$ROOT/var/lib/docker/volumes/pib-data/_data" \
  "$ROOT/var/lib/containerd/io.containerd.metadata.v1.bolt" \
  "$ROOT/var/lib/containerd/io.containerd.snapshotter.v1.overlayfs/snapshots/1"
printf 'raspberrypi\n' > "$ROOT/etc/hostname"
printf 'ID=raspbian\n' > "$ROOT/etc/os-release"
printf '127.0.0.1 localhost\n' > "$ROOT/etc/hosts"
printf 'installed-runtime\n' > "$ROOT/home/pib/.hermes/hermes-agent/main.py"
printf 'pib config\n' > "$ROOT/home/pib/.hermes/config.yaml"
printf 'cached deb package\n' > "$ROOT/var/cache/apt/archives/example.deb"
printf 'apt package index\n' > "$ROOT/var/lib/apt/lists/package-index"
printf 'pip cache\n' > "$ROOT/home/pib/.cache/pip/wheel"
printf 'required model\n' > "$ROOT/home/pib/.cache/pib-models/model.bin"
printf 'npm cache\n' > "$ROOT/home/pib/.npm/_cacache/item"
printf 'chromium cache\n' > "$ROOT/home/pib/.config/chromium/component_crx_cache/item"
printf 'duplicate model download\n' > "$ROOT/home/pib/supertonic3-cache/model.part"
printf 'venv test runtime\n' > "$ROOT/home/pib/.test-venv/bin/python"
printf 'build swap\n' > "$ROOT/swapfile-build"
printf 'ollama backend\n' > "$ROOT/usr/local/lib/ollama/cuda_v13/lib.so"
printf 'bundled-skill\n' > "$ROOT/home/pib/.hermes/skills/.bundled_manifest"
printf 'skill code\n' > "$ROOT/home/pib/.hermes/skills/private-skill/SKILL.md"
printf 'nested skill secret\n' > "$ROOT/home/pib/.hermes/skills/private-skill/.env"
printf 'secret\n' > "$ROOT/home/pib/.hermes/.env"
printf 'token\n' > "$ROOT/home/pib/.hermes/auth.json"
printf 'private session\n' > "$ROOT/home/pib/.hermes/sessions/session.json"
printf 'private memory\n' > "$ROOT/home/pib/.hermes/memories/MEMORY.md"
printf 'profile secret\n' > "$ROOT/home/pib/.hermes/profiles/work/.env"
printf 'mcp token\n' > "$ROOT/home/pib/.hermes/mcp-tokens/token.json"
printf 'stale\n' > "$ROOT/var/lib/docker/containers/id123/config.v2.json"
printf 'container user data\n' > "$ROOT/var/lib/docker/overlay2/a1b2c3/diff/user-data"
printf 'a1b2c3\n' > "$ROOT/var/lib/docker/image/overlay2/layerdb/mounts/id123/mount-id"
printf 'layer\n' > "$ROOT/var/lib/docker/overlay2/layer123/data"
printf 'keep-volume\n' > "$ROOT/var/lib/docker/volumes/pib-data/_data/keep.txt"
printf 'db\n' > "$ROOT/var/lib/containerd/io.containerd.metadata.v1.bolt/meta.db"
printf 'snapshot\n' > "$ROOT/var/lib/containerd/io.containerd.snapshotter.v1.overlayfs/snapshots/1/fs"
printf 'swap-data\n' > "$ROOT/var/swap"

mkdir -p "$ROOT/root" "$ROOT/home/test-user" "$ROOT/tmp" "$ROOT/var/tmp"
printf 'root:x:0:0:root:/root:/bin/bash\npib:x:1000:1000:pib:/home/pib:/bin/bash\ntest:x:1001:1001:test:/home/test-user:/bin/bash\n' > "$ROOT/etc/passwd"
printf 'private\n' > "$ROOT/root/.bash_history"
printf 'private\n' > "$ROOT/home/test-user/.zsh_history"
printf 'private\n' > "$ROOT/home/pib/.bash_history"
printf 'temporary\n' > "$ROOT/tmp/.hidden"
printf 'temporary\n' > "$ROOT/var/tmp/file"
bash "$REPO_ROOT/wsl/cleanup-pib.sh" --root "$ROOT" --template-offline --apply
test -f "$ROOT/var/lib/docker/volumes/pib-data/_data/keep.txt"
test -d "$ROOT/home/pib/.cache/pip"
bash "$REPO_ROOT/wsl/cleanup-pib-compact.sh" --root "$ROOT" --apply
test ! -e "$ROOT/root/.bash_history"
test ! -e "$ROOT/home/test-user/.zsh_history"
test ! -e "$ROOT/home/pib/.bash_history"
test -z "$(find "$ROOT/tmp" "$ROOT/var/tmp" -mindepth 1 -print -quit)"

test -d "$ROOT/var/lib/docker/containers"
test -d "$ROOT/var/lib/docker/image"
test -z "$(find "$ROOT/var/lib/docker/containers" -mindepth 1 -print -quit)"
test -z "$(find "$ROOT/var/lib/docker/volumes" -mindepth 1 -print -quit)"
test -d "$ROOT/var/lib/containerd"
test ! -e "$ROOT/var/lib/docker/overlay2/layer123"
test ! -e "$ROOT/var/lib/docker/overlay2/a1b2c3"
test -z "$(find "$ROOT/var/lib/docker/image" -mindepth 1 -print -quit)"
test -z "$(find "$ROOT/var/lib/containerd" -mindepth 1 -print -quit)"
test -f "$ROOT/home/pib/.hermes/hermes-agent/main.py"
test -f "$ROOT/home/pib/.hermes/config.yaml"
test ! -e "$ROOT/home/pib/.hermes/cache"
test -f "$ROOT/home/pib/.hermes/skills/.bundled_manifest"
test -f "$ROOT/home/pib/.hermes/skills/private-skill/SKILL.md"
test ! -e "$ROOT/home/pib/.hermes/skills/private-skill/.env"
test ! -e "$ROOT/var/cache/apt/archives/example.deb"
test -f "$ROOT/var/lib/apt/lists/package-index"
test ! -e "$ROOT/home/pib/.cache/pip"
test -f "$ROOT/home/pib/.cache/pib-models/model.bin"
test ! -e "$ROOT/home/pib/.npm"
test ! -e "$ROOT/home/pib/.config/chromium/component_crx_cache"
test ! -e "$ROOT/home/pib/supertonic3-cache"
test ! -e "$ROOT/home/pib/.test-venv"
test ! -e "$ROOT/swapfile-build"
test ! -e "$ROOT/usr/local/lib/ollama/cuda_v13"
test ! -e "$ROOT/var/swap"
test ! -e "$ROOT/home/pib/.hermes/.env"
test ! -e "$ROOT/home/pib/.hermes/auth.json"
test ! -e "$ROOT/home/pib/.hermes/sessions"
test ! -e "$ROOT/home/pib/.hermes/memories"
test ! -e "$ROOT/home/pib/.hermes/profiles"
test ! -e "$ROOT/home/pib/.hermes/mcp-tokens"

# A valid mounted Linux root may not have the PIB account yet. Template
# cleanup must still allow a dry-run, without creating that account.
NO_PIB_ROOT="$TMP_ROOT/no-pib-root"
mkdir -p "$NO_PIB_ROOT/etc" "$NO_PIB_ROOT/usr" "$NO_PIB_ROOT/var"
printf 'ID=debian\n' > "$NO_PIB_ROOT/etc/os-release"
printf 'raspberrypi\n' > "$NO_PIB_ROOT/etc/hostname"
printf '127.0.0.1 localhost\n' > "$NO_PIB_ROOT/etc/hosts"
bash "$REPO_ROOT/wsl/cleanup-pib.sh" --root "$NO_PIB_ROOT" --template-offline
test ! -e "$NO_PIB_ROOT/home/pib"
printf 'PASS: user state, credentials, swap, disposable caches, Docker images, and containerd layers removed; Hermes installation retained.\n'
