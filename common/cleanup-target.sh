# Shared target selection for standalone cleanup commands.
fail() { printf '[pib-cleanup] ERROR: %s\n' "$*" >&2; exit 2; }
say() { printf '[pib-cleanup] %s\n' "$*"; }
parse_cleanup_target() {
  ROOT=""
  APPLY=0
  local selected=0 live=0
  while (($#)); do
    case "$1" in
      --live) (( ! selected )) || fail 'Choose one target.'; selected=1; live=1; shift ;;
      --root)
        (( $# >= 2 && ! selected )) || fail '--root requires one target path.'
        selected=1; ROOT="$2"; shift 2 ;;
      --apply) APPLY=1; shift ;;
      *) fail "Unknown option: $1" ;;
    esac
  done
  (( selected )) || fail 'Choose --live or --root PATH.'
  if (( live )); then
    [[ -d /home/pib && -f /etc/os-release ]] || fail 'Expected a running PIB system.'
  else
    [[ -n "$ROOT" && -d "$ROOT" ]] || fail 'Expected a mounted image root.'
    ROOT="$(realpath -e -- "$ROOT")" || fail 'Cannot resolve image root.'
    [[ "$ROOT" != / && -f "$ROOT/etc/os-release" && -d "$ROOT/usr" && -d "$ROOT/var" ]] ||
      fail 'Expected a copied Linux root, never the running root.'
  fi
  (( ! APPLY || EUID == 0 )) || fail 'Run with sudo to apply cleanup.'
}
rooted() { printf '%s%s' "$ROOT" "$1"; }
check_target_dir() {
  local resolved
  resolved="$(realpath -m -- "$1")" || fail "Cannot resolve $1"
  [[ "$resolved" == "$ROOT/"* ]] || fail "Path escapes target root: $1"
}
