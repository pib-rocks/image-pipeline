#!/usr/bin/env bash
set -uo pipefail
SCRIPT_STARTED=$SECONDS

# Remove PIB handoff residue, or sanitize an offline image for templating.
SCRIPT_PATH="$(realpath -- "${BASH_SOURCE[0]}")"
TARGET=""
ROOT="/"
ROOT_MODE=0
INCLUDE_WIFI=0
IMAGE_TEMPLATE=0
TEMPLATE_OFFLINE=0
APPLY=0
AFTER_REIMAGE=0
ERRORS=0

usage() {
  cat <<'EOF'
cleanup-pib.sh - remove PIB handoff residue or sanitize an offline template image.

The default cleanup removes recognized PIB setup/update logs and installer
backups. --image-template is an offline-only cleanup for a copied root filesystem:
it removes per-device identities, known credentials, user histories and state,
saved Wi-Fi configuration, cloud-init instance data, regenerable caches, build
residue, and swap files. Hermes source/runtime, skills, plugins, configuration,
installed software, active voice models, and PIB deployment files are preserved;
Hermes user state and known credentials are removed. Docker and containerd image,
cache, container, and volume data are cleared to reduce the template size, while
their installed binaries and configuration remain. It resets the hostname to
`raspberrypi`, removes the system random seed, and preserves the existing pib
password hash.

Use --template-offline to retain Docker/containerd state and caches for
offline startup. Compact mode removes cached .deb files in the standard APT
archive, Chromium and pip caches, and Hermes caches. APT package lists and
PIB model caches are retained. Both modes remove swap files and known credentials.
Retained container metadata and volumes are not audited for embedded secrets.
This removes the credential locations listed here, not arbitrary secrets
embedded in application data or configuration. Review the report and manage PIB
application secrets separately. The default is a dry-run.

Usage:
  cleanup-pib.sh [--include-wifi] [--apply]
  cleanup-pib.sh --target USER@HOST [--include-wifi] [--apply]
  cleanup-pib.sh --target USER@HOST --after-reimage [--include-wifi] [--apply]
  cleanup-pib.sh --root MOUNTED_ROOT [--include-wifi] [--apply]
  cleanup-pib.sh --root MOUNTED_ROOT --image-template [--apply]
  cleanup-pib.sh --root MOUNTED_ROOT --template-offline [--apply]

Options:
  --target USER@HOST  Bootstrap the shared PIB SSH key if present, then copy
                      this script to the Pi over SSH and run it there. If no
                      local key exists, offer to create one; declining keeps
                      interactive password authentication. Stops if another
                      PIB SSH workflow holds the local lock.
  --after-reimage     Explicitly recover a changed host key after a planned OS
                      reimage. The saved key changes only after SSH login succeeds.
                      Stops if known_hosts_pib changed during recovery.
  --root PATH         Clean an offline Linux root filesystem mounted at PATH.
  --include-wifi      Also remove Netplan wifis sections while preserving
                      other interfaces. This can
                      prevent a future Wi-Fi connection or end the current SSH link.
  --image-template   Sanitize known OS/device/user credential residue. Requires
                      --root and is intended only for a copied image root.
  --apply             Perform the cleanup; without it, only print the plan.
  -h, --help          Show this help.

Examples:
  sudo ./cleanup-pib.sh
  ./cleanup-pib.sh --target pib@robot --include-wifi --apply
  ./cleanup-pib.sh --target pib@robot --after-reimage
  sudo ./cleanup-pib.sh --root /mnt/pi-root --include-wifi --apply

Offline mode requires the Raspberry Pi Linux root partition to be mounted on a
Linux system. Template mode also requires cleaning the copied boot partition's
Imager seed files in the image pipeline; this script only handles the root.
EOF
}

fail() { printf '[pib-cleanup] ERROR: %s\n' "$*" >&2; exit 2; }
say() { printf '[pib-cleanup] %s\n' "$*"; }
cleanup_finish() {
  local status=$?
  say "Cleanup elapsed_seconds=$((SECONDS - SCRIPT_STARTED)) exit_code=$status."
}
trap cleanup_finish EXIT

while (($#)); do
  case "$1" in
    --target)
      (($# >= 2)) || fail '--target requires USER@HOST.'
      [[ -z "$TARGET" ]] || fail '--target may be specified only once.'
      TARGET="$2"
      shift 2
      ;;
    --root)
      (($# >= 2)) || fail '--root requires a mounted root path.'
      ((ROOT_MODE == 0)) || fail '--root may be specified only once.'
      ROOT_MODE=1
      ROOT="$2"
      shift 2
      ;;
    --include-wifi) INCLUDE_WIFI=1; shift ;;
    --image-template) IMAGE_TEMPLATE=1; TEMPLATE_OFFLINE=0; INCLUDE_WIFI=1; shift ;;
    --template-offline) IMAGE_TEMPLATE=1; TEMPLATE_OFFLINE=1; INCLUDE_WIFI=1; shift ;;
    --after-reimage) AFTER_REIMAGE=1; shift ;;
    --apply) APPLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "unknown option: $1" ;;
  esac
done

[[ -z "$TARGET" || $ROOT_MODE -eq 0 ]] || fail '--target and --root cannot be combined.'
(( AFTER_REIMAGE == 0 )) || [[ -n "$TARGET" ]] || fail '--after-reimage requires --target.'
if (( IMAGE_TEMPLATE )); then
  (( ROOT_MODE )) || fail 'Template cleanup requires --root; it cannot run on a live or remote system.'
fi
if [[ -n "$TARGET" ]]; then
  [[ "$TARGET" =~ ^[A-Za-z0-9_][A-Za-z0-9_.@:-]*$ ]] || fail 'target must be a simple USER@HOST or HOST value.'
  command -v ssh >/dev/null 2>&1 || fail 'ssh is required for --target.'
  command -v scp >/dev/null 2>&1 || fail 'scp is required for --target.'
  command -v ssh-keygen >/dev/null 2>&1 || fail 'ssh-keygen is required for --target.'

  ssh_directory="$HOME/.ssh"
  identity="$ssh_directory/id_ed25519_pib"
  public_key="$identity.pub"
  known_hosts="$ssh_directory/known_hosts_pib"
  mkdir -p -- "$ssh_directory" || fail 'could not create the local SSH directory.'
  touch -- "$known_hosts" || fail 'could not create the PIB known-hosts file.'
  chmod 700 "$ssh_directory" || fail 'could not secure the local SSH directory.'
  chmod 600 "$known_hosts" || fail 'could not secure the PIB known-hosts file.'
  lock_path="$ssh_directory/known_hosts_pib.lock"
  # shortcut: this serializes PIB scripts only; raw SSH/SCP commands bypass this lock.
  if ! (set -o noclobber; printf 'pid=%s\nstarted=%s\n' "$$" "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" >"$lock_path") 2>/dev/null; then
    lock_owner="$(cat -- "$lock_path" 2>/dev/null || true)"
    fail "another PIB SSH workflow holds $lock_path: $lock_owner. If stale, verify the owner has stopped and remove the lock file manually."
  fi
  recovery_known_hosts=''
  candidate_known_hosts=''
  release_target_ssh_lock() {
    if [[ -f "$lock_path" ]] && grep -qx "pid=$$" "$lock_path"; then rm -f -- "$lock_path"; fi
  }
  cleanup_target_ssh() {
    [[ -z "$recovery_known_hosts" ]] || rm -f -- "$recovery_known_hosts"
    [[ -z "$candidate_known_hosts" ]] || rm -f -- "$candidate_known_hosts" "$candidate_known_hosts.old"
    release_target_ssh_lock
  }
  trap cleanup_target_ssh EXIT
  chmod 600 "$lock_path" || fail 'could not secure the PIB SSH lock file.'

  ssh_config="$(ssh -G "$TARGET" 2>/dev/null)" || fail "could not resolve SSH configuration for $TARGET."
  ssh_hostname="$(awk '$1 == "hostname" { print $2; exit }' <<<"$ssh_config")"
  ssh_port="$(awk '$1 == "port" { print $2; exit }' <<<"$ssh_config")"
  ssh_host_key_alias="$(awk '$1 == "hostkeyalias" { print $2; exit }' <<<"$ssh_config")"
  [[ -n "$ssh_hostname" && "$ssh_port" =~ ^[0-9]+$ ]] || fail "SSH returned incomplete host configuration for $TARGET."
  if [[ -n "$ssh_host_key_alias" && "$ssh_host_key_alias" != none ]]; then
    ssh_host_key_name="$ssh_host_key_alias"
  elif [[ "$ssh_port" != 22 ]]; then
    ssh_host_key_name="[$ssh_hostname]:$ssh_port"
  else
    ssh_host_key_name="$ssh_hostname"
  fi
  ssh_host="$ssh_host_key_name"

  connection_known_hosts="$known_hosts"
  if (( AFTER_REIMAGE )); then
    known_hosts_snapshot="$(sha256sum "$known_hosts" | awk '{print $1}')" || fail 'could not fingerprint PIB known-hosts file.'
    recovery_known_hosts="$(mktemp "$ssh_directory/.known_hosts_pib_recovery.XXXXXX")" || fail 'could not create temporary host-key file.'
    chmod 600 "$recovery_known_hosts" || fail 'could not secure the temporary host-key file.'
    connection_known_hosts="$recovery_known_hosts"
  fi
  ssh_options=(-o PreferredAuthentications=publickey,password -o PasswordAuthentication=yes
    -o StrictHostKeyChecking=accept-new -o CheckHostIP=no -o HashKnownHosts=no -o GlobalKnownHostsFile=none
    -o "UserKnownHostsFile=\"$connection_known_hosts\"")

  commit_recovered_host_key() {
    [[ -s "$recovery_known_hosts" ]] || fail "SSH did not record a host key for $ssh_host."
    candidate_known_hosts="$(mktemp "$ssh_directory/.known_hosts_pib_update.XXXXXX")" || fail 'could not create a temporary PIB known-hosts file.'
    cp -- "$known_hosts" "$candidate_known_hosts" || fail 'could not copy PIB known-hosts file.'
    ssh-keygen -R "$ssh_host" -f "$candidate_known_hosts" >/dev/null 2>&1 || fail "could not prepare the saved host key for $ssh_host."
    rm -f -- "$candidate_known_hosts.old"
    if [[ -s "$candidate_known_hosts" ]] && [[ "$(tail -c 1 "$candidate_known_hosts" | wc -l)" -eq 0 ]]; then
      printf '\n' >> "$candidate_known_hosts" || fail 'could not separate saved host-key entries.'
    fi
    cat -- "$recovery_known_hosts" >> "$candidate_known_hosts" || fail 'could not add the authenticated host key.'
    chmod 600 "$candidate_known_hosts" || fail 'could not secure the updated PIB known-hosts file.'
    current_hash="$(sha256sum "$known_hosts" | awk '{print $1}')" || fail 'could not recheck PIB known-hosts file.'
    [[ "$current_hash" == "$known_hosts_snapshot" ]] || fail 'known_hosts_pib changed during recovery. No update was made; stop other SSH sessions and retry.'
    mv -f -- "$candidate_known_hosts" "$known_hosts" || fail 'could not save the authenticated host key.'
    candidate_known_hosts=''
    rm -f -- "$recovery_known_hosts"
    recovery_known_hosts=''
    for ((option_index = 0; option_index < ${#ssh_options[@]}; option_index++)); do
      if [[ "${ssh_options[$option_index]}" == UserKnownHostsFile=* ]]; then
        ssh_options[$option_index]="UserKnownHostsFile=\"$known_hosts\""
      fi
    done
    say "Saved the new host key for $ssh_host after successful SSH authentication."
  }
  if [[ ! -f "$identity" ]]; then
    answer=''
    if [[ -r /dev/tty ]]; then
      read -r -p 'No local PIB SSH key exists. Create one now? [y/N] ' answer </dev/tty || answer=''
    fi
    if [[ "$answer" =~ ^([Yy]|[Yy][Ee][Ss])$ ]]; then
      ssh-keygen -t ed25519 -f "$identity" -C 'PIB workstation key' || fail 'could not create the local PIB SSH key.'
    else
      say 'No key created; continuing with interactive password authentication.'
    fi
  fi

  if [[ -f "$identity" ]]; then
    if [[ ! -f "$public_key" ]]; then
      public_key_tmp="${public_key}.tmp.$$"
      if ssh-keygen -y -f "$identity" >"$public_key_tmp"; then
        read -r derived_type derived_data _ <"$public_key_tmp" || { rm -f -- "$public_key_tmp"; fail 'could not read the derived PIB public key.'; }
        [[ "$derived_type" == ssh-ed25519 && "$derived_data" =~ ^[A-Za-z0-9+/]+=*$ ]] || { rm -f -- "$public_key_tmp"; fail 'derived key is not a valid Ed25519 public key.'; }
        chmod 644 "$public_key_tmp" || { rm -f -- "$public_key_tmp"; fail 'could not set permissions on the derived public key.'; }
        mv -- "$public_key_tmp" "$public_key" || { rm -f -- "$public_key_tmp"; fail 'could not save the derived PIB public key.'; }
      else
        rm -f -- "$public_key_tmp"
        fail 'could not derive the PIB public key.'
      fi
    fi
    read -r key_type key_data _ <"$public_key" || fail 'could not read the PIB public key.'
    [[ "$key_type" == ssh-ed25519 && "$key_data" =~ ^[A-Za-z0-9+/]+=*$ ]] || fail 'expected an Ed25519 public key in the local PIB key file.'
    key_line="$key_type $key_data"
    ssh_options+=(-i "$identity" -o IdentitiesOnly=yes)
    remote_key_command="$(cat <<EOF
set -eu
umask 077
key_file="\$HOME/.ssh/authorized_keys"
mkdir -p "\$HOME/.ssh"
touch "\$key_file"
if [ -s "\$key_file" ] && [ "\$(tail -c 1 "\$key_file" | wc -l)" -eq 0 ]; then
  printf '\\n' >> "\$key_file"
fi
if ! grep -qxF -- '$key_line' "\$key_file"; then
  printf '%s\\n' '$key_line' >> "\$key_file"
fi
chmod 700 "\$HOME/.ssh"
chmod 600 "\$key_file"
EOF
)"
    say "Checking or installing the PIB public key on $TARGET. Enter the Pi password if SSH asks for it."
    ssh "${ssh_options[@]}" -tt "$TARGET" "$remote_key_command" || fail "SSH key bootstrap failed for $TARGET."
    if (( AFTER_REIMAGE )); then commit_recovered_host_key; fi
  elif (( AFTER_REIMAGE )); then
    say "Authenticating to $TARGET to verify the reimaged host before updating its saved key."
    ssh "${ssh_options[@]}" -tt "$TARGET" true || fail "SSH recovery login failed for $TARGET; the saved host key was kept."
    commit_recovered_host_key
  fi

  remote_dir="$(ssh "${ssh_options[@]}" "$TARGET" 'mktemp -d /var/tmp/pib-cleanup.XXXXXX')" || fail 'could not create remote staging directory.'
  [[ "$remote_dir" =~ ^/var/tmp/pib-cleanup\.[A-Za-z0-9]+$ ]] || fail 'remote staging path was unexpected.'
  remote_script="$remote_dir/cleanup-pib.sh"
  cleanup_remote() { ssh "${ssh_options[@]}" "$TARGET" "rm -f -- '$remote_script'; rmdir -- '$remote_dir' 2>/dev/null || true" >/dev/null 2>&1 || true; cleanup_target_ssh; }
  trap cleanup_remote EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP

  say "Uploading cleanup script to $TARGET."
  scp "${ssh_options[@]}" -- "$SCRIPT_PATH" "$TARGET:$remote_script" || fail 'could not upload cleanup script.'
  release_target_ssh_lock

  remote_args=""
  (( INCLUDE_WIFI )) && remote_args="$remote_args --include-wifi"
  (( APPLY )) && remote_args="$remote_args --apply"
  say "Running remote cleanup on $TARGET."
  ssh "${ssh_options[@]}" -tt "$TARGET" "sudo bash '$remote_script'$remote_args"
  remote_status=$?
  exit "$remote_status"
fi

if (( ROOT_MODE )); then
  [[ -d "$ROOT" ]] || fail "mounted root does not exist: $ROOT"
  ROOT="$(realpath -e -- "$ROOT")" || fail 'could not resolve mounted root.'
  [[ "$ROOT" != / ]] || fail 'refusing to use / as an offline root.'
  [[ -f "$ROOT/etc/os-release" && -d "$ROOT/usr" && -d "$ROOT/var" ]] || \
    fail "expected a mounted Linux root filesystem (etc/os-release, usr, and var) under $ROOT."
else
  [[ -d /home/pib ]] || fail '/home/pib was not found; use --root for an offline filesystem.'
fi

if (( APPLY && EUID != 0 )); then
  fail 'run with sudo when using --apply.'
fi

rooted() {
  if (( ROOT_MODE )); then printf '%s%s' "$ROOT" "$1"; else printf '%s' "$1"; fi
}

netplan_strip_wifi() {
  awk '
    BEGIN { network_indent = -1; wifi_indent = -1 }
    function indent(line, copy) {
      copy = line
      sub(/[^ ].*$/, "", copy)
      return length(copy)
    }
    /^network:[[:space:]]*(#[^[:cntrl:]]*)?$/ {
      in_network = 1
      network_indent = indent($0)
      wifi_indent = -1
      print
      next
    }
    {
      blank_or_comment = ($0 ~ /^[[:space:]]*($|#)/)
      if (in_network && !blank_or_comment && indent($0) <= network_indent) {
        in_network = 0
        wifi_indent = -1
      }
      if (!blank_or_comment && wifi_indent < 0 &&
          $0 ~ /(^|[[:space:],{])["\047]?wifis["\047]?[[:space:]]*:/) {
        found = 1
        if (!in_network || indent($0) <= network_indent || $0 !~ /^[ ]+wifis:[[:space:]]*(#.*)?$/) {
          unsupported = 1
        }
      }
      if (in_network && wifi_indent < 0 && indent($0) > network_indent &&
          $0 ~ /^[ ]+wifis:[[:space:]]*(#.*)?$/) {
        wifi_indent = indent($0)
        removed = 1
        next
      }
      if (wifi_indent >= 0) {
        if ($0 ~ /^[[:space:]]*$/) next
        if ($0 ~ /^[[:space:]]*#/ && indent($0) > wifi_indent) next
        if (indent($0) > wifi_indent) next
        wifi_indent = -1
      }
      print
    }
    END {
      if (unsupported) exit 2
      if (removed) exit 0
      exit 1
    }
  ' "$1"
}

declare -a candidates=() netplan_wifi_files=() template_paths=() truncate_paths=() remove_file_paths=() hermes_paths=()
estimate_cleanup_space() {
  local total=0 bytes path other covered
  local -A seen=()
  local -a targets=() unique=()
  targets+=("${candidates[@]}" "${template_paths[@]}" "${hermes_paths[@]}" "${truncate_paths[@]}" "${remove_file_paths[@]}")
  if (( IMAGE_TEMPLATE && ! TEMPLATE_OFFLINE )); then
    targets+=("$docker_root" "$containerd_root")
  fi
  for path in "${targets[@]}"; do
    [[ -e "$path" || -L "$path" ]] || continue
    [[ -z "${seen[$path]+x}" ]] || continue
    seen[$path]=1
    covered=0
    for other in "${targets[@]}"; do
      [[ "$other" != "$path" && ( "$path" == "$other"/* ) ]] || continue
      [[ -e "$other" || -L "$other" ]] || continue
      covered=1
      break
    done
    (( covered )) || unique+=("$path")
  done
  say 'Estimated allocated space affected (apparent/reclaimable bytes can differ):'
  for path in "${unique[@]}"; do
    if ! bytes="$(du -sx -B1 -- "$path" 2>/dev/null | cut -f1)" || [[ ! "$bytes" =~ ^[0-9]+$ ]]; then
      say "  $path: size unavailable; excluded from total"
      continue
    fi
    say "  $path: $bytes bytes"
    total=$((total + bytes))
  done
  for path in "${netplan_wifi_files[@]}"; do
    say "  $path: partially rewritten; excluded from total"
  done
  say "Estimated space to free: $total bytes ($((total / 1048576)) MiB, rounded down). Actual reclaimed space can differ."
}
add_named_files() {
  local base="$1" pattern path
  shift
  for pattern in "$@"; do
    for path in "$base"/$pattern; do
      [[ -f "$path" || -L "$path" ]] || continue
      candidates+=("$path")
    done
  done
}

home="$(rooted /home/pib)"
for name in pib-install.log pib-update.log pib-first-install-bootstrap.log setup-pib-docker-build.log; do
  add_named_files "$home" "$name" "$name.*"
done
add_named_files "$home" 'setup-pib.sh.bak-*'

state_log="$(rooted /home/pib/.local/state/pib-install/gui-terminal.log)"
[[ -f "$state_log" || -L "$state_log" ]] && candidates+=("$state_log")
update_log="$(rooted /home/pib/app/.update/update.log)"
[[ -f "$update_log" || -L "$update_log" ]] && candidates+=("$update_log")

if (( IMAGE_TEMPLATE )); then
  add_named_files "$(rooted /etc/ssh)" 'ssh_host_*'
  template_paths+=("$(rooted /home/pib/.ssh)" "$(rooted /home/pib/.aws)" \
    "$(rooted /home/pib/.azure)" "$(rooted /home/pib/.docker)" \
    "$(rooted /home/pib/.gnupg)" "$(rooted /home/pib/.kube)" \
    "$(rooted /home/pib/.config/gcloud)" "$(rooted /home/pib/.config/gh)" \
    "$(rooted /home/pib/.local/share/keyrings)")
  hermes_home="$(rooted /home/pib/.hermes)"
  if [[ -e "$hermes_home" || -L "$hermes_home" ]]; then
    [[ -d "$hermes_home" && ! -L "$hermes_home" ]] || fail 'refusing to sanitize a non-directory or symlinked Hermes home.'
    for path in sessions memories logs plans workspace home checkpoints backups state-snapshots profiles cron knowledge preferences; do
      [[ -e "$hermes_home/$path" || -L "$hermes_home/$path" ]] && hermes_paths+=("$hermes_home/$path")
    done
    if (( ! TEMPLATE_OFFLINE )); then
      while IFS= read -r -d '' path; do hermes_paths+=("$path"); done < <(
      find "$hermes_home" -path "$hermes_home/hermes-agent" -prune -o \
        -type d \( -name cache -o -name '*_cache' -o -name '*-cache' \) -print0
      )
    fi
    for name in SOUL.md MEMORY.md USER.md todo.json system_prompt.md AGENTS.md CLAUDE.md .cursorrules desktop.json active_profile gateway.pid gateway_state.json processes.json auth.lock state.db state.db-shm state.db-wal hermes_state.db response_store.db response_store.db-shm response_store.db-wal .hermes_history errors.log; do
      [[ -f "$hermes_home/$name" || -L "$hermes_home/$name" ]] && hermes_paths+=("$hermes_home/$name")
    done
    while IFS= read -r -d '' path; do hermes_paths+=("$path"); done < <(
      find "$hermes_home" -path "$hermes_home/hermes-agent" -prune -o \
        \( -type d \( -name mcp-tokens -o -name vault -o -name proxy -o -name chrome-debug -o -name platforms -o -name browser-profiles -o -name .ssh -o -name .aws -o -name .gnupg -o -name .kube -o -name .docker -o -name .azure \) \
        -o -type d \( -path '*/.config/gcloud' -o -path '*/.config/gh' -o -path '*/weixin/accounts' \) \
        -o -type f \( -name '.env' -o -name '.envrc' -o -name '.op.env' -o -name 'npmrc' -o -name '.npmrc' -o -name 'auth.json' -o -name 'auth.json.*' -o -name '.env.bak*' -o -name 'config.yaml.bak-*' -o -name 'honcho.json' -o -name 'mem0.json' -o -name 'teams_pipeline_store.json' \) \) -print0
    )
  fi
  if (( ! TEMPLATE_OFFLINE )); then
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
    while IFS= read -r -d '' path; do candidates+=("$path"); done < <(
      find "$apt_archive_dir" -maxdepth 1 -type f -name '*.deb' -print0
    )
  fi
  template_paths+=("$(rooted /home/pib/.test-venv)" "$(rooted /home/pib/.npm)" \
    "$(rooted /home/pib/supertonic3-cache)" "$(rooted /home/pib/.cache/chromium)" \
    "$(rooted /home/pib/.cache/pip)" \
    "$(rooted /home/pib/.config/chromium/CertificateRevocation)" \
    "$(rooted /home/pib/.config/chromium/component_crx_cache)" \
    "$(rooted /home/pib/.config/chromium/extensions_crx_cache)" \
    "$(rooted /usr/local/lib/ollama/cuda_v12)" \
    "$(rooted /usr/local/lib/ollama/cuda_v13)")
  fi
  remove_file_paths+=("$(rooted /swapfile-build)" "$(rooted /var/swap)")
  for name in .netrc .git-credentials .bash_history .zsh_history .python_history .lesshst .npmrc .envrc; do
    path="$(rooted "/home/pib/$name")"
    [[ -f "$path" || -L "$path" ]] && candidates+=("$path")
  done
  for path in "$(rooted /var/lib/cloud/instances)" "$(rooted /var/lib/cloud/instance)" \
    "$(rooted /var/lib/cloud/seed)" \
    "$(rooted /var/lib/cloud/data)" "$(rooted /var/lib/cloud/sem)" \
    "$(rooted /var/lib/cloud/scripts)" "$(rooted /var/lib/systemd/random-seed)"; do
    [[ -e "$path" || -L "$path" ]] && template_paths+=("$path")
  done
  machine_id="$(rooted /etc/machine-id)"
  [[ -f "$machine_id" && ! -L "$machine_id" ]] && truncate_paths+=("$machine_id")
  dbus_machine_id="$(rooted /var/lib/dbus/machine-id)"
  [[ -f "$dbus_machine_id" && ! -L "$dbus_machine_id" ]] && truncate_paths+=("$dbus_machine_id")
  if [[ -d "$(rooted /var/log)" ]]; then
    while IFS= read -r -d '' path; do
      [[ -f "$path" && ! -L "$path" ]] || continue
      truncate_paths+=("$path")
    done < <(find "$(rooted /var/log)" -type f -print0 2>/dev/null)
  fi
fi

if (( INCLUDE_WIFI )); then
  (( EUID == 0 )) || fail 'run with sudo to inspect saved Netplan Wi-Fi configuration.'
  # This PiOS image stores its saved Wi-Fi profile in Netplan.
  netplan_dir="$(rooted /etc/netplan)"
  if [[ -L "$netplan_dir" ]]; then
    fail 'refusing to inspect symlinked /etc/netplan during Wi-Fi cleanup.'
  elif [[ -d "$netplan_dir" ]]; then
    if find "$netplan_dir" -mindepth 1 -maxdepth 1 -type l \( -name '*.yaml' -o -name '*.yml' \) -print -quit | grep -q .; then
      fail 'refusing to leave symlinked Netplan YAML unchecked during Wi-Fi cleanup.'
    fi
    while IFS= read -r -d '' path; do
      [[ -f "$path" && ! -L "$path" ]] || continue
      if netplan_strip_wifi "$path" >/dev/null 2>&1; then
        netplan_wifi_files+=("$path")
      else
        netplan_status=$?
        (( netplan_status == 1 )) || fail "unsupported Netplan Wi-Fi YAML; refusing to continue: $path"
      fi
    done < <(find "$netplan_dir" -mindepth 1 -maxdepth 1 -type f \( -name '*.yaml' -o -name '*.yml' \) -print0 2>/dev/null)
  fi
fi
if (( IMAGE_TEMPLATE )); then
  say 'Template-only sanitization candidates:'
  for path in "${template_paths[@]}"; do say "  remove tree $path"; done
  for path in "${hermes_paths[@]}"; do say "  remove Hermes user data or credential $path"; done
  for path in "${truncate_paths[@]}"; do say "  empty file $path"; done
  for path in "${remove_file_paths[@]}"; do say "  remove regenerable swap file $path"; done
  say '  set /etc/hostname and its 127.0.1.1 entry in /etc/hosts to raspberrypi'
  say '  enable a first-boot systemd service to generate missing SSH host keys, whether or not Imager enables SSH'
  say '  autologin marker is temporarily disabled; configure NetworkManager to ignore container veth interfaces'
  say '  configure NetworkManager to ignore container veth interfaces'
  if (( TEMPLATE_OFFLINE )); then
    say '  retain Docker/containerd state and caches for local startup; retained application data is not audited for secrets'
  else
    say '  remove disposable caches, build residue, swap files, Docker images/cache, and containerd runtime data'
  fi
  say '  retain installed software, Hermes runtime, active voice models, and PIB deployment files'
fi

say 'Purpose: prepare a PIB system or image for client handoff by removing known setup residue.'
say "Mode: $([[ $APPLY -eq 1 ]] && printf apply || printf dry-run)"
say 'PIB log and installer backup candidates:'
if ((${#candidates[@]})); then
  for path in "${candidates[@]}"; do say "  $path"; done
else
  say '  (none found)'
fi
if (( INCLUDE_WIFI )); then
  if ((${#netplan_wifi_files[@]})); then
    say 'Saved Netplan Wi-Fi cleanup candidates:'
    for path in "${netplan_wifi_files[@]}"; do say "  remove Netplan wifis section from $path"; done
  else
    say 'No Netplan Wi-Fi configuration found.'
  fi
fi

if (( ! APPLY )); then
  estimate_cleanup_space
  say 'Dry-run only. Add --apply to perform this cleanup.'
  exit 0
fi

for path in "${candidates[@]}"; do
  [[ -e "$path" || -L "$path" ]] || continue
  say "Removing $path"
  rm -f -- "$path" || { say "WARNING: could not remove $path"; ERRORS=$((ERRORS + 1)); }
done

for path in "${template_paths[@]}"; do
  [[ -e "$path" || -L "$path" ]] || continue
  say "Removing tree $path"
  rm -rf --one-file-system -- "$path" || { say "WARNING: could not remove $path"; ERRORS=$((ERRORS + 1)); }
done

for path in "${hermes_paths[@]}"; do
  [[ -e "$path" || -L "$path" ]] || continue
  [[ ! -L "$path" ]] || { say "WARNING: refusing to remove symlinked Hermes state path: $path"; ERRORS=$((ERRORS + 1)); continue; }
  say "Removing Hermes user data or credential $path"
  rm -rf --one-file-system -- "$path" || { say "WARNING: could not remove $path"; ERRORS=$((ERRORS + 1)); }
done

for path in "${remove_file_paths[@]}"; do
  [[ -e "$path" || -L "$path" ]] || continue
  if [[ -L "$path" || ! -f "$path" ]]; then
    say "WARNING: refusing to remove non-regular swap path $path"
    ERRORS=$((ERRORS + 1))
    continue
  fi
  say "Removing regenerable swap file $path"
  rm -f -- "$path" || { say "WARNING: could not remove $path"; ERRORS=$((ERRORS + 1)); }
done

for path in "${truncate_paths[@]}"; do
  [[ -f "$path" && ! -L "$path" ]] || continue
  say "Emptying $path"
  : > "$path" || { say "WARNING: could not empty $path"; ERRORS=$((ERRORS + 1)); }
done

if (( IMAGE_TEMPLATE && ! TEMPLATE_OFFLINE )); then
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
fi

if (( IMAGE_TEMPLATE )); then
  userconf_dir="$(rooted /var/lib/userconf-pi)"
  nm_conf_dir="$(rooted /etc/NetworkManager/conf.d)"
  for directory in "$userconf_dir" "$nm_conf_dir"; do
    resolved_dir="$(realpath -m -- "$directory")" || fail "could not resolve $directory"
    [[ "$resolved_dir" == "$ROOT/"* ]] || fail "refusing directory outside image: $directory"
    mkdir -p -- "$directory" || fail "could not create $directory"
  done
  # Temporarily disabled: Imager's user setup can replace an existing account.
  # marker="$userconf_dir/autologin"
  # [[ ! -L "$marker" && ( ! -e "$marker" || -f "$marker" ) ]] || fail 'invalid userconf-pi autologin marker.'
  # touch -- "$marker" || fail 'could not create userconf-pi autologin marker.'
  # chmod 0644 -- "$marker" || fail 'could not set autologin marker permissions.'

  veth_config="$nm_conf_dir/90-pib-veth-unmanaged.conf"
  veth_settings=$'[device-pib-veth]\nmatch-device=interface-name:veth*\nmanaged=0'
  [[ ! -L "$veth_config" && ( ! -e "$veth_config" || -f "$veth_config" ) ]] || fail 'invalid NetworkManager veth configuration.'
  if [[ -e "$veth_config" ]] && [[ "$(cat -- "$veth_config")" != "$veth_settings" ]]; then
    fail "refusing to overwrite existing NetworkManager configuration: $veth_config"
  fi
  printf '%s\n' "$veth_settings" > "$veth_config" || fail 'could not write NetworkManager veth configuration.'
  chmod 0644 -- "$veth_config" || fail 'could not set NetworkManager configuration permissions.'
  say 'Autologin marker temporarily disabled; configured NetworkManager veth handling.'

  hostname_file="$(rooted /etc/hostname)"
  hosts_file="$(rooted /etc/hosts)"
  [[ -f "$hostname_file" && ! -L "$hostname_file" ]] || fail 'template mode requires a regular /etc/hostname file.'
  [[ -f "$hosts_file" && ! -L "$hosts_file" ]] || fail 'template mode requires a regular /etc/hosts file.'
  printf 'raspberrypi\n' > "$hostname_file" || { say 'WARNING: could not reset /etc/hostname'; ERRORS=$((ERRORS + 1)); }

  ssh_service_dir="$(rooted /etc/systemd/system)"
  ssh_dropin_dir="$ssh_service_dir/ssh.service.d"
  ssh_keygen_unit="$ssh_service_dir/pib-ssh-hostkeys.service"
  ssh_dropin="$ssh_dropin_dir/99-pib-hostkeys.conf"
  ssh_keygen_wants="$(rooted /etc/systemd/system/multi-user.target.wants)"
  ssh_keygen_link="$ssh_keygen_wants/pib-ssh-hostkeys.service"
  if mkdir -p -- "$ssh_dropin_dir" &&
    cat > "$ssh_keygen_unit" <<'EOF'
[Unit]
Description=Generate missing PIB OpenSSH server host keys at boot
ConditionPathExists=!/etc/ssh/ssh_host_ed25519_key
After=local-fs.target
Before=ssh.service
Before=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/bin/ssh-keygen -A

[Install]
WantedBy=multi-user.target
EOF
  then
    chmod 0644 "$ssh_keygen_unit"
    cat > "$ssh_dropin" <<'EOF'
[Unit]
Requires=pib-ssh-hostkeys.service
After=pib-ssh-hostkeys.service
EOF
    if [[ $? -eq 0 ]] && mkdir -p -- "$ssh_keygen_wants" &&
      ln -sfn -- ../pib-ssh-hostkeys.service "$ssh_keygen_link"; then
      chmod 0644 "$ssh_dropin"
      say 'Enabled first-boot SSH host-key generation through multi-user.target, independent of Imager SSH customization.'
    else
      say 'WARNING: could not install SSH host-key startup hook.'
      ERRORS=$((ERRORS + 1))
    fi
  else
    say 'WARNING: could not install SSH host-key generation service.'
    ERRORS=$((ERRORS + 1))
  fi

  temp_hosts="$(mktemp "${hosts_file}.cleanup.XXXXXX")" || fail 'could not stage /etc/hosts update.'
  if awk '
    BEGIN { OFS="\t"; found=0 }
    /^[[:space:]]*127\.0\.1\.1([[:space:]]|$)/ { print "127.0.1.1", "raspberrypi"; found=1; next }
    { print }
    END { if (!found) print "127.0.1.1", "raspberrypi" }
  ' "$hosts_file" > "$temp_hosts"; then
    chown --reference="$hosts_file" "$temp_hosts" 2>/dev/null || true
    chmod --reference="$hosts_file" "$temp_hosts" 2>/dev/null || true
    if mv -f -- "$temp_hosts" "$hosts_file"; then
      say 'Reset image hostname to raspberrypi.'
    else
      rm -f -- "$temp_hosts"
      say 'WARNING: could not update /etc/hosts'
      ERRORS=$((ERRORS + 1))
    fi
  else
    rm -f -- "$temp_hosts"
    say 'WARNING: could not read /etc/hosts'
    ERRORS=$((ERRORS + 1))
  fi
fi

for path in "${netplan_wifi_files[@]}"; do
  [[ -f "$path" && ! -L "$path" ]] || continue
  temp_file="$(mktemp "${path}.cleanup.XXXXXX")" || { ERRORS=$((ERRORS + 1)); continue; }
  if netplan_strip_wifi "$path" > "$temp_file"; then
    chown --reference="$path" "$temp_file" 2>/dev/null || true
    chmod --reference="$path" "$temp_file" 2>/dev/null || true
    if mv -f -- "$temp_file" "$path"; then
      say "Removed saved Wi-Fi section from Netplan file $path"
    else
      rm -f -- "$temp_file"
      say "WARNING: could not update Netplan file $path"
      ERRORS=$((ERRORS + 1))
    fi
  else
    rm -f -- "$temp_file"
    say "WARNING: could not safely remove Wi-Fi section from Netplan file $path"
    ERRORS=$((ERRORS + 1))
  fi
done

if (( ERRORS )); then
  say "Cleanup finished with $ERRORS warning(s)."
  exit 1
fi
say 'Cleanup completed.'
