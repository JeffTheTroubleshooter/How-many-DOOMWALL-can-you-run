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
