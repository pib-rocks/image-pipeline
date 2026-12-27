#!/usr/bin/env bash
set -uo pipefail
SCRIPT_STARTED=$SECONDS

# Remove PIB handoff residue, or sanitize an offline image for templating.
ROOT="/"
ROOT_MODE=0
INCLUDE_WIFI=0
IMAGE_TEMPLATE=0
APPLY=0
ERRORS=0

usage() {
  cat <<'EOF'
cleanup-pib.sh - clean PIB handoff residue or sanitize a template.

Template cleanup preserves Docker/containerd data and caches. Known credentials,
histories, logs, device identity and Hermes personal state are removed.
Installed software, models and PIB deployment files are retained. Retained
application data may contain secrets and requires separate review.

Usage:
  cleanup-pib.sh --root MOUNTED_ROOT --template-offline [--apply]
  cleanup-pib.sh --root MOUNTED_ROOT [--include-wifi] [--apply]

Without --apply the script only prints the plan.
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
    --root)
      (($# >= 2)) || fail '--root requires a mounted root path.'
      ((ROOT_MODE == 0)) || fail '--root may be specified only once.'
      ROOT_MODE=1
      ROOT="$2"
      shift 2
      ;;
    --include-wifi) INCLUDE_WIFI=1; shift ;;
    --image-template) fail 'Use --template-offline and run cleanup-pib-compact.sh separately for compact mode.' ;;
    --template-offline) IMAGE_TEMPLATE=1; INCLUDE_WIFI=1; shift ;;
    --apply) APPLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "unknown option: $1" ;;
  esac
done

(( ROOT_MODE )) || fail 'Use --root for an offline filesystem.'
[[ -d "$ROOT" ]] || fail "mounted root does not exist: $ROOT"
ROOT="$(realpath -e -- "$ROOT")" || fail 'could not resolve mounted root.'
[[ "$ROOT" != / ]] || fail 'refusing to use / as an offline root.'
[[ -f "$ROOT/etc/os-release" && -d "$ROOT/usr" && -d "$ROOT/var" ]] ||
  fail "expected a mounted Linux root filesystem under $ROOT."

if (( APPLY && EUID != 0 )); then
  fail 'run with sudo when using --apply.'
fi

rooted() {
  if (( ROOT_MODE )); then printf '%s%s' "$ROOT" "$1"; else printf '%s' "$1"; fi
}

# Reject symlinked directory chains before scanning or deleting files.
for path in "$(rooted /home/pib)" "$(rooted /home/pib/.hermes)" "$(rooted /var/log)" "$(rooted /etc)"; do
  [[ "$(realpath -m -- "$path")" == "$path" ]] || fail "Refusing symlinked directory: $path"
done

declare -a candidates=() template_paths=() truncate_paths=() remove_file_paths=() hermes_paths=()
estimate_cleanup_space() {
  local total=0 bytes path other covered
  local -A seen=()
  local -a targets=() unique=()
  targets+=("${candidates[@]}" "${template_paths[@]}" "${hermes_paths[@]}" "${truncate_paths[@]}" "${remove_file_paths[@]}")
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
  remove_file_paths+=("$(rooted /swapfile-build)" "$(rooted /var/swap)")
  # Histories can contain credentials. Read account homes from the image,
  # never from the WSL host, and do not follow symlinked home directories.
  passwd_file="$(rooted /etc/passwd)"
  if [[ -f "$passwd_file" && ! -L "$passwd_file" ]]; then
    while IFS=: read -r account _ uid _ _ account_home _; do
      [[ "$uid" =~ ^[0-9]+$ ]] || continue
      (( uid == 0 || (uid >= 1000 && uid < 65534) )) || continue
      [[ "$account_home" == /root || "$account_home" == /home/* ]] || continue
      account_dir="$(rooted "$account_home")"
      [[ -d "$account_dir" ]] || continue
      [[ "$(realpath -e -- "$account_dir")" == "$account_dir" ]] || fail "refusing symlinked or noncanonical home: $account_dir"
      for history in .bash_history .zsh_history .python_history .lesshst .ash_history .sh_history .local/share/fish/fish_history; do
        history_path="$account_dir/$history"
        [[ -e "$history_path" || -L "$history_path" ]] || continue
        [[ "$(realpath -e -- "$(dirname -- "$history_path")")" == "$(dirname -- "$history_path")" ]] || fail "refusing symlinked history directory: $history_path"
        candidates+=("$history_path")
      done
    done < "$passwd_file"
  fi
  # Running services may be using temporary files.
  for temp_dir in "$(rooted /tmp)" "$(rooted /var/tmp)"; do
    [[ -e "$temp_dir" || -L "$temp_dir" ]] || continue
    [[ -d "$temp_dir" && "$(realpath -e -- "$temp_dir")" == "$temp_dir" ]] || fail "refusing symlinked temporary directory: $temp_dir"
    while IFS= read -r -d '' path; do template_paths+=("$path"); done < <(find "$temp_dir" -mindepth 1 -maxdepth 1 -print0)
  done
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
  if [[ -d "$(rooted /var/log)" ]]; then
    while IFS= read -r -d '' path; do
      [[ -f "$path" && ! -L "$path" ]] || continue
      truncate_paths+=("$path")
    done < <(find "$(rooted /var/log)" -type f -print0 2>/dev/null)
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
  say '  configure NetworkManager to ignore container veth interfaces'
  say '  retain Docker/containerd state and caches; retained application data is not audited for secrets'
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
common_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../common" && pwd)"
target_args=(--root "$ROOT")
run_common_cleanup() {
  if (( INCLUDE_WIFI )); then
    bash "$common_dir/cleanup-netplan.sh" "${target_args[@]}" "$@" || return 1
  fi
  if (( IMAGE_TEMPLATE )); then
    bash "$common_dir/reset-device-identity.sh" "${target_args[@]}" "$@" || return 1
  fi
}
# Check parents of all selected paths before any destructive operation.
for path in "${candidates[@]}" "${template_paths[@]}" "${hermes_paths[@]}" "${truncate_paths[@]}" "${remove_file_paths[@]}"; do
  parent="$(dirname -- "$path")"
  [[ "$(realpath -m -- "$parent")" == "$parent" ]] || fail "Refusing symlinked parent: $path"
done
run_common_cleanup || fail 'Common cleanup preflight failed.'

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

run_common_cleanup --apply || fail 'Common cleanup failed.'

if (( ERRORS )); then
  say "Cleanup finished with $ERRORS warning(s)."
  exit 1
fi
say 'Cleanup completed.'
