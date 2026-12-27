#!/usr/bin/env bash
set -Eeuo pipefail

case "${1:-}" in
  -h|--help)
    echo 'Usage: prepare-pib-template.sh [--apply]'
    echo 'Clean a dedicated robot and shut down after successful cleanup.'
    exit 0 ;;
  ""|--apply) ;;
  *) echo 'Usage: prepare-pib-template.sh [--apply]' >&2; exit 2 ;;
esac
(( $# <= 1 )) || { echo 'Too many arguments.' >&2; exit 2; }

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [[ "${1:-}" == --apply ]]; then
  (( EUID == 0 )) || { echo 'Run with sudo to prepare the robot.' >&2; exit 1; }
  command -v shutdown >/dev/null
fi
bash "$script_dir/cleanup-pib.sh" "$@"
if [[ "${1:-}" == --apply ]]; then
  echo 'Cleanup complete. Shutting down in 10 seconds. Capture without booting again.'
  sleep 10
  shutdown -h now
fi
