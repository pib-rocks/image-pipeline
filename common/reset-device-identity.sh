#!/usr/bin/env bash
set -uo pipefail
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$script_dir/cleanup-target.sh"
parse_cleanup_target "$@"
ERRORS=0

for directory in /etc /etc/ssh /etc/systemd/system /etc/systemd/system/ssh.service.d /etc/systemd/system/multi-user.target.wants /etc/NetworkManager/conf.d /var/lib/dbus; do
  directory_path="$(rooted "$directory")"
  check_target_dir "$directory_path"
  [[ ! -e "$directory_path" || -d "$directory_path" ]] || fail "Expected directory: $directory_path"
done
hostname_file="$(rooted /etc/hostname)"
hosts_file="$(rooted /etc/hosts)"
[[ -f "$hostname_file" && ! -L "$hostname_file" && -f "$hosts_file" && ! -L "$hosts_file" ]] ||
  fail 'Expected regular hostname and hosts files.'
veth_config="$(rooted /etc/NetworkManager/conf.d/90-pib-veth-unmanaged.conf)"
veth_settings=$'[device-pib-veth]\nmatch-device=interface-name:veth*\nmanaged=0'
if [[ -e "$veth_config" || -L "$veth_config" ]]; then
  [[ -f "$veth_config" && ! -L "$veth_config" && "$(cat -- "$veth_config")" == "$veth_settings" ]] ||
    fail 'Refusing to overwrite an existing NetworkManager configuration.'
fi
unit="$(rooted /etc/systemd/system/pib-ssh-hostkeys.service)"
dropin="$(rooted /etc/systemd/system/ssh.service.d/99-pib-hostkeys.conf)"
link="$(rooted /etc/systemd/system/multi-user.target.wants/pib-ssh-hostkeys.service)"
unit_content="$(cat <<'EOF'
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
)"
dropin_content="$(cat <<'EOF'
[Unit]
Requires=pib-ssh-hostkeys.service
After=pib-ssh-hostkeys.service
EOF
)"
for path in "$unit" "$dropin"; do
  if [[ -e "$path" || -L "$path" ]]; then
    [[ -f "$path" && ! -L "$path" ]] || fail "Refusing non-regular service file: $path"
  fi
done
[[ ! -e "$unit" || "$(cat -- "$unit")" == "$unit_content" ]] || fail "Conflicting service: $unit"
[[ ! -e "$dropin" || "$(cat -- "$dropin")" == "$dropin_content" ]] || fail "Conflicting drop-in: $dropin"
if [[ -e "$link" || -L "$link" ]]; then
  [[ -L "$link" && "$(readlink -- "$link")" == ../pib-ssh-hostkeys.service ]] ||
    fail "Conflicting service link: $link"
fi
say 'Reset hostname, machine IDs and SSH host keys; install the next-boot key generator.'
(( APPLY )) || { say 'Dry run. Add --apply to reset identity.'; exit 0; }
mkdir -p -- "$(dirname -- "$dropin")" "$(dirname -- "$link")" "$(dirname -- "$veth_config")" ||
  fail 'Could not create configuration directories.'
printf '%s\n' "$unit_content" > "$unit" || fail 'Could not write SSH key service.'
printf '%s\n' "$dropin_content" > "$dropin" || fail 'Could not write SSH key drop-in.'
chmod 0644 "$unit" "$dropin" || fail 'Could not set service permissions.'
ln -sfnT -- ../pib-ssh-hostkeys.service "$link" || fail 'Could not enable SSH key service.'
printf '%s\n' "$veth_settings" > "$veth_config" || fail 'Could not write NetworkManager configuration.'
chmod 0644 "$veth_config" || fail 'Could not set NetworkManager permissions.'
printf 'raspberrypi\n' > "$hostname_file" || fail 'Could not reset hostname.'
temp_hosts="$(mktemp "${hosts_file}.cleanup.XXXXXX")" || fail 'Could not stage hosts file.'
if ! awk '
  BEGIN { OFS="\t"; found=0 }
  /^[[:space:]]*127\.0\.1\.1([[:space:]]|$)/ { print "127.0.1.1", "raspberrypi"; found=1; next }
  { print }
  END { if (!found) print "127.0.1.1", "raspberrypi" }
' "$hosts_file" > "$temp_hosts"; then
  rm -f -- "$temp_hosts"
  fail 'Could not update hosts file.'
fi
chown --reference="$hosts_file" "$temp_hosts" && chmod --reference="$hosts_file" "$temp_hosts" &&
  mv -fT -- "$temp_hosts" "$hosts_file" || fail 'Could not install hosts file.'
for path in "$(rooted /etc/machine-id)" "$(rooted /var/lib/dbus/machine-id)"; do
  if [[ -f "$path" && ! -L "$path" ]]; then
    : > "$path" || { say "WARNING: could not reset $path"; ERRORS=$((ERRORS + 1)); }
  fi
done
if (( ! ERRORS )); then
  for path in "$(rooted /etc/ssh)"/ssh_host_*; do
    [[ -f "$path" || -L "$path" ]] || continue
    rm -f -- "$path" || { say "WARNING: could not remove $path"; ERRORS=$((ERRORS + 1)); }
  done
fi
(( ! ERRORS )) || fail 'Device identity reset failed.'
