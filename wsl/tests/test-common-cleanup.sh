#!/usr/bin/env bash
set -Eeuo pipefail
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
root="$tmp/root"
mkdir -p "$root/etc/netplan" "$root/etc/ssh" "$root/usr" "$root/var"
printf 'ID=raspbian\n' > "$root/etc/os-release"
printf 'old-name\n' > "$root/etc/hostname"
printf '127.0.1.1 old-name\n' > "$root/etc/hosts"
printf 'old-id\n' > "$root/etc/machine-id"
printf 'old-key\n' > "$root/etc/ssh/ssh_host_ed25519_key"
cat > "$root/etc/netplan/01-test.yaml" <<'EOF'
network:
  version: 2
  ethernets:
    eth0:
      dhcp4: true
  wifis:
# A comment does not end the block
    wlan0:
      access-points:
        test: {}
EOF
bash "$repo/common/cleanup-netplan.sh" --root "$root"
grep -q 'wifis:' "$root/etc/netplan/01-test.yaml"
bash "$repo/common/cleanup-netplan.sh" --root "$root" --apply
if grep -Eq 'wifis:|wlan0:|test:' "$root/etc/netplan/01-test.yaml"; then
  echo 'Wi-Fi credentials remain in Netplan' >&2
  exit 1
fi
grep -q 'eth0:' "$root/etc/netplan/01-test.yaml"
bash "$repo/common/reset-device-identity.sh" --root "$root"
test -s "$root/etc/machine-id"
bash "$repo/common/reset-device-identity.sh" --root "$root" --apply
test ! -s "$root/etc/machine-id"
test ! -e "$root/etc/ssh/ssh_host_ed25519_key"
grep -qx raspberrypi "$root/etc/hostname"
test -f "$root/etc/systemd/system/pib-ssh-hostkeys.service"
test -L "$root/etc/systemd/system/multi-user.target.wants/pib-ssh-hostkeys.service"
printf 'preserve-id\n' > "$root/etc/machine-id"
printf 'custom service\n' > "$root/etc/systemd/system/pib-ssh-hostkeys.service"
if bash "$repo/common/reset-device-identity.sh" --root "$root" --apply; then
  echo 'Conflicting service was accepted' >&2
  exit 1
fi
grep -qx preserve-id "$root/etc/machine-id"

bad="$tmp/bad"
mkdir -p "$bad/etc" "$bad/usr" "$bad/var" "$bad/home/pib" "$tmp/outside/gh"
printf 'ID=raspbian\n' > "$bad/etc/os-release"
printf 'old-name\n' > "$bad/etc/hostname"
printf '127.0.1.1 old-name\n' > "$bad/etc/hosts"
printf 'keep\n' > "$tmp/outside/gh/keep"
ln -s "$tmp/outside" "$bad/home/pib/.config"
if bash "$repo/wsl/cleanup-pib.sh" --root "$bad" --template-offline --apply >"$tmp/error" 2>&1; then
  echo 'Escaping symlink was accepted' >&2
  exit 1
fi
grep -Eq 'Refusing symlinked parent|symlinked.*directory' "$tmp/error"
test -f "$tmp/outside/gh/keep"
rm -- "$bad/home/pib/.config"
mkdir -p "$bad/home/pib" "$bad/etc/systemd/system"
printf 'conflict\n' > "$bad/etc/systemd/system/ssh.service.d"
printf 'keep-id\n' > "$bad/etc/machine-id"
printf 'keep-log\n' > "$bad/home/pib/pib-install.log"
if bash "$repo/wsl/cleanup-pib.sh" --root "$bad" --template-offline --apply >"$tmp/error" 2>&1; then
  echo 'Directory conflict was accepted' >&2
  exit 1
fi
grep -q 'Expected directory:' "$tmp/error"
grep -qx keep-id "$bad/etc/machine-id"
grep -qx keep-log "$bad/home/pib/pib-install.log"
rm -- "$bad/etc/systemd/system/ssh.service.d"
mkdir -p "$bad/etc/netplan" "$bad/etc/ssh"
printf 'network:\n  version: 2\n  wifis:\n    wlan0: {}\n' > "$bad/etc/netplan/test.yaml"
printf 'keep-key\n' > "$bad/etc/ssh/ssh_host_ed25519_key"
bash "$repo/wsl/cleanup-pib.sh" --root "$bad" --apply
grep -q 'wifis:' "$bad/etc/netplan/test.yaml"
grep -qx keep-key "$bad/etc/ssh/ssh_host_ed25519_key"
bash "$repo/wsl/cleanup-pib.sh" --root "$bad" --include-wifi --apply
! grep -q 'wifis:' "$bad/etc/netplan/test.yaml"
grep -qx keep-key "$bad/etc/ssh/ssh_host_ed25519_key"
echo 'PASS: shared Netplan and identity cleanup on a temporary root.'
