#!/usr/bin/env bash
set -uo pipefail
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$script_dir/cleanup-target.sh"
parse_cleanup_target "$@"
ERRORS=0

(( EUID == 0 )) || fail 'Run with sudo to inspect Netplan.'
netplan_dir="$(rooted /etc/netplan)"
check_target_dir "$netplan_dir"
[[ ! -L "$netplan_dir" ]] || fail 'Refusing symlinked Netplan directory.'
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
      # Comments do not end a YAML block, regardless of indentation.
      if (blank_or_comment) {
        if (wifi_indent < 0) print
        next
      }
      if (in_network && indent($0) <= network_indent) {
        in_network = 0
        wifi_indent = -1
      }
      if (wifi_indent < 0 &&
          $0 ~ /(^|[[:space:],{])["\047]?wifis["\047]?[[:space:]]*:/) {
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


files=()
if [[ -d "$netplan_dir" ]]; then
  for path in "$netplan_dir"/*.yaml "$netplan_dir"/*.yml; do
    [[ -e "$path" || -L "$path" ]] || continue
    [[ -f "$path" && ! -L "$path" ]] || fail "Refusing non-regular Netplan file: $path"
    if netplan_strip_wifi "$path" >/dev/null 2>&1; then
      files+=("$path")
    else
      status=$?
      (( status == 1 )) || fail "Unsupported Netplan Wi-Fi YAML: $path"
    fi
  done
fi
for path in "${files[@]}"; do say "Remove Wi-Fi section: $path"; done
(( APPLY )) || { say 'Dry run. Add --apply to edit Netplan.'; exit 0; }
for path in "${files[@]}"; do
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


(( ! ERRORS )) || fail 'Netplan cleanup failed.'
