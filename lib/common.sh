# shellcheck shell=bash
# Shared bits for the DOOM WALL Proxmox scripts. Not meant to be run directly.
# HERE = this lib/ folder, ROOT = the doom-wall folder (works no matter which script sourced us)
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
# config/doomwall.conf is your own settings file; start it from the example the first time
if [ ! -f "$ROOT/config/doomwall.conf" ] && [ -f "$ROOT/config/doomwall.conf.example" ]; then
  cp "$ROOT/config/doomwall.conf.example" "$ROOT/config/doomwall.conf" 2>/dev/null || true
fi
DW="python3 $HERE/dw.py"
cfg() { $DW get "$1"; }
die() { echo "ERROR: $*" >&2; exit 1; }
need_root_pve() {
  [ -n "$DOOMWALL_TEST" ] && return 0   # box tests with fake pvesh/pct
  [ "$(id -u)" = 0 ] || die "run this as root in the Proxmox node's Shell."
  command -v pct >/dev/null && command -v pvesh >/dev/null || die "this must run on a Proxmox node."
}
# Prints the list "id node status" for the target ("all" or a node name)
our_containers() { $DW list "${1:-all}"; }
# SSH to another cluster node using Proxmox's own per-node host keys (no known_hosts edits, keys still checked)
node_ssh() { local node=$1 ip=$2; shift 2
  ssh -o BatchMode=yes -o ConnectTimeout=8 -o HostKeyAlias="$node" \
      -o UserKnownHostsFile="${DOOMWALL_PVE:-/etc/pve}/nodes/$node/ssh_known_hosts" root@"$ip" "$@"; }

# Install the dashboard service (same steps setup.py uses) when it is missing.
install_dashboard_unit() {
  local unit="${DOOMWALL_SYSTEMD:-/etc/systemd/system}/doomwall-dashboard.service"
  cp "$ROOT/dashboard/doomwall-dashboard.service" "$unit" && systemctl daemon-reload && systemctl enable doomwall-dashboard >/dev/null 2>&1
}
# Is there a wall to work on? Installs a missing dashboard service; REFUSES (return 1) when the DOOM network,
# containers or settings are missing, because adding containers or restarting the dashboard cannot fix those.
wall_ready() {
  local out line fatal=0
  out=$($DW check-wall 2>&1) || true
  while IFS= read -r line; do
    case "$line" in
      FATAL*) echo "  !! ${line#FATAL }"; fatal=1 ;;
      UNIT-MISSING*)
        echo "  The dashboard service is missing; installing it (doomwall-dashboard)..."
        if install_dashboard_unit; then echo "  dashboard service installed."; else echo "  !! could not install the dashboard service"; fatal=1; fi ;;
    esac
  done <<<"$out"
  if [ "$fatal" = 1 ]; then
    echo
    echo "The wall is not set up here yet. Run ./doomwall.sh and choose 1 (First-time setup) first."
    echo "Nothing was changed."
    return 1
  fi
  return 0
}
# Shows whether a round is running (dead bots stay dead until one is started).
round_note() {
  local base="${DOOMWALL_DASH_URL:-http://127.0.0.1:$(cfg DASHBOARD_PORT 2>/dev/null || echo 8080)}" r
  r=$(curl -s -m 3 "$base/api/round" 2>/dev/null) || r=""
  case "$r" in
    *'"state": "running"'*) echo "Round:     running" ;;
    "") echo "Round:     dashboard not reachable at $base" ;;
    *) echo "Round:     NO round is running. Bots that die stay dead (the tile shows SIGNAL LOST)."
       echo "           Open the dashboard and press START ROUND (Endless keeps every tile alive)." ;;
  esac
}
