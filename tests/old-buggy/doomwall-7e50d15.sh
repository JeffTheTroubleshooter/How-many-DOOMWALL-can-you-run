#!/bin/bash
# Interactive menu for the DOOM WALL. Run as root on a Proxmox node:
#   ./doomwall.sh
#
# Optional non-interactive shortcuts (same actions as the numbered menu):
#   ./doomwall.sh setup [--dry-run ...]
#   ./doomwall.sh status
#   ./doomwall.sh add 50 [--dry-run]
#   ./doomwall.sh restart-dashboard
#   ./doomwall.sh remove-added
#   ./doomwall.sh uninstall [--dry-run]
#   ./doomwall.sh --help
#
# It never touches a non-doomwall guest or vmbr0 / the cluster network.
source "$(dirname "$0")/common.sh"

trap 'echo; echo "Interrupted. Nothing extra was changed."; exit 130' INT

usage() {
  sed -n '2,14p' "$0"
}

# ---- helpers ---------------------------------------------------------------

pause() { [ -t 0 ] && read -r -p "Press Enter to return to the menu..." _; }

ask_choice() {
  # usage: ask_choice "prompt"  (reads a line; empty on EOF)
  local c
  if ! read -r -p "$1" c; then
    echo
    return 1
  fi
  printf '%s\n' "$c"
}

# Every container tagged doomwall, on every node: "id node status"
# (not limited to the ranges in doomwall.conf).
list_tagged_cts() {
  python3 - "${DOOMWALL_PVE:-/etc/pve}" <<'PY'
import json, os, re, subprocess, sys
pve = sys.argv[1]
tagged = {}
nodes_dir = os.path.join(pve, "nodes")
if os.path.isdir(nodes_dir):
    for node in sorted(os.listdir(nodes_dir)):
        d = os.path.join(nodes_dir, node, "lxc")
        if not os.path.isdir(d):
            continue
        for fn in os.listdir(d):
            if not fn.endswith(".conf"):
                continue
            path = os.path.join(d, fn)
            try:
                text = open(path).read()
            except OSError:
                continue
            tags = ""
            for line in text.splitlines():
                if line.startswith("tags:"):
                    tags = line
                    break
                if line.startswith("["):
                    break
            if "doomwall" not in tags:
                continue
            try:
                vid = int(fn[:-5])
            except ValueError:
                continue
            tagged[(node, vid)] = "unknown"
try:
    p = subprocess.run(
        ["pvesh", "get", "/cluster/resources", "--output-format", "json"],
        capture_output=True, text=True, timeout=30,
    )
    if p.returncode == 0:
        for r in json.loads(p.stdout or "[]") or []:
            if r.get("type") != "lxc":
                continue
            key = (r.get("node"), int(r["vmid"]))
            if key in tagged:
                tagged[key] = r.get("status") or "unknown"
except Exception:
    pass
for (node, vid), st in sorted(tagged.items(), key=lambda x: (x[0][0], x[0][1])):
    print(vid, node, st)
PY
}

# Pretty list: count per node + compressed ID ranges. Prints total on stdout
# as the last "TOTAL N" line is written to fd 3? Simpler: print and echo total at end.
print_tagged_plan() {
  local list=$1
  python3 -c '
import sys
from collections import defaultdict
rows = [ln.split() for ln in sys.stdin if ln.strip()]
by = defaultdict(list)
for rec in rows:
    if len(rec) < 2:
        continue
    vid, node = int(rec[0]), rec[1]
    st = rec[2] if len(rec) > 2 else "?"
    by[node].append((vid, st))
def ranges(ids):
    if not ids:
        return ""
    ids = sorted(ids)
    out, a, b = [], ids[0], ids[0]
    for x in ids[1:]:
        if x == b + 1:
            b = x
        else:
            out.append(str(a) if a == b else "%d-%d" % (a, b))
            a = b = x
    out.append(str(a) if a == b else "%d-%d" % (a, b))
    return ", ".join(out)
total = 0
for node in sorted(by):
    ids = [v for v, _ in by[node]]
    nrun = sum(1 for _, st in by[node] if st == "running")
    total += len(ids)
    print("  %s  (%d containers, %d running):  %s" % (node, len(ids), nrun, ranges(ids)))
print()
print("Total: %d containers tagged doomwall." % total)
' <<EOF
$list
EOF
}

dashboard_url() {
  local port node ip
  port=$(cfg DASHBOARD_PORT 2>/dev/null); port=${port:-8080}
  node=$($DW local-node 2>/dev/null || true)
  ip=""
  [ -n "$node" ] && ip=$($DW node-ip "$node" 2>/dev/null || true)
  if [ -n "$ip" ]; then
    echo "http://$ip:$port"
  else
    echo "http://127.0.0.1:$port"
  fi
}

# Stop and destroy one tagged CT. Local: pct. Remote: node_ssh + pct
# (same approach as add-more / create-containers). Cluster pvesh is the fallback.
destroy_one() {
  local id=$1 node=$2
  local loc ip
  loc=$($DW local-node 2>/dev/null || true)
  if [ "$node" = "$loc" ]; then
    pct stop "$id" >/dev/null 2>&1 || true
    if pct destroy "$id" --purge 1 >/dev/null 2>&1; then
      return 0
    fi
  else
    ip=$($DW node-ip "$node" 2>/dev/null || true)
    if [ -n "$ip" ]; then
      if node_ssh "$node" "$ip" "pct stop $id >/dev/null 2>&1 || true; pct destroy $id --purge 1"; then
        return 0
      fi
    fi
  fi
  pvesh create "/nodes/$node/lxc/$id/status/stop" >/dev/null 2>&1 || true
  pvesh delete "/nodes/$node/lxc/$id" --purge 1 >/dev/null 2>&1
}

# ---- actions ---------------------------------------------------------------

do_setup() {
  echo
  echo "Starting first-time setup (doomwall-setup.sh)."
  echo "It will look at the cluster, ask how many containers, and require YES before changing anything."
  echo "vmbr0 is never changed."
  echo
  "$ROOT/doomwall-setup.sh" "$@"
}

do_status() {
  echo
  "$HERE/scale.sh" --status || true
  echo
  echo "Dashboard: $(dashboard_url)"
  echo "Service:   doomwall-dashboard  (systemd)"
}

do_add() {
  local n="" dry=0 a
  for a in "$@"; do
    case "$a" in
      --dry-run|-n) dry=1 ;;
      *) n=$a ;;
    esac
  done
  if [ -z "$n" ]; then
    n=$(ask_choice "How many more containers to add? " ) || return 0
  fi
  [[ "$n" =~ ^[1-9][0-9]*$ ]] || { echo "Please enter a positive number."; return 0; }
  if [ "$dry" = 1 ]; then
    "$HERE/add-more.sh" --dry-run "$n"
    return $?
  fi
  echo
  "$HERE/add-more.sh" --dry-run "$n" || { echo "Dry run failed (or not enough room). Nothing was created."; return 1; }
  echo
  local go
  go=$(ask_choice "Proceed and create them? [y/N] ") || return 0
  case "$go" in
    y|Y|yes|YES)
      "$HERE/add-more.sh" "$n"
      ;;
    *)
      echo "Cancelled. Nothing was created."
      ;;
  esac
}


do_restart_dashboard() {
  echo "Restarting doomwall-dashboard..."
  if systemctl restart doomwall-dashboard; then
    echo "Dashboard restarted.  $(dashboard_url)"
  else
    echo "systemctl restart failed. Is the service installed on this node?"
    return 1
  fi
}

do_remove_added() {
  echo
  echo "This deletes ONLY the containers recorded by add-more.sh (add-more-state.json)."
  echo "The original wall stays. Other guests are never touched."
  echo
  "$HERE/add-more.sh" --remove-added
}

# ---- full uninstall --------------------------------------------------------
# What setup.py creates for the network (and what we remove):
#   SDN VXLAN zone "dwall", vnet "doomnet" (tag 7777), subnet 10.77.0.0/16
#   (IPAM id dwall-10.77.0.0-16), then pvesh set /cluster/sdn
#   /etc/network/interfaces.d/doomwall-gw  (dashboard address 10.77.0.1 on doomnet)
#   leftover old single-node bridge: interfaces.d/doomwall (vmbr77) and
#   /etc/network/doomwall-vmbr77.disabled
# Setup does not add iptables, dnsmasq, or NAT rules.
ZONE_NAME="dwall"
VNET_NAME="doomnet"
SUBNET_ID="dwall-10.77.0.0-16"
netd_dir() { echo "${DOOMWALL_NETD:-/etc/network/interfaces.d}"; }
gw_file() { echo "$(netd_dir)/doomwall-gw"; }
old_vmbr77_file() { echo "$(netd_dir)/doomwall"; }
disabled_vmbr77_file() { echo "$(dirname "$(netd_dir)")/doomwall-vmbr77.disabled"; }

# JSON from pvesh, or empty array
pvesh_json() {
  python3 -c '
import json, subprocess, sys
cmd = ["pvesh", "get"] + sys.argv[1:] + ["--output-format", "json"]
p = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
if p.returncode != 0:
    print("[]")
    sys.exit(0)
try:
    json.loads(p.stdout or "[]")
except Exception:
    print("[]"); sys.exit(0)
sys.stdout.write(p.stdout or "[]")
' "$@"
}

list_cluster_nodes() {
  # "name ip local|remote"
  python3 -c '
import json, os, subprocess, sys
p = subprocess.run(["pvesh", "get", "/cluster/status", "--output-format", "json"],
                   capture_output=True, text=True, timeout=30)
try:
    rows = json.loads(p.stdout or "[]")
except Exception:
    rows = []
loc = os.environ.get("DOOMWALL_NODE") or os.uname().nodename.split(".")[0]
for x in rows:
    if x.get("type") != "node":
        continue
    name = x.get("name") or ""
    ip = x.get("ip") or ""
    local = "local" if (x.get("local") or name == loc) else "remote"
    print(name, ip, local)
'
}

preview_network() {
  python3 -c '
import json, os, sys
zones = json.loads(sys.argv[1] or "[]")
vnets = json.loads(sys.argv[2] or "[]")
subs  = json.loads(sys.argv[3] or "[]")
gw, old, disabled = sys.argv[4], sys.argv[5], sys.argv[6]
zone_ok = any(z.get("zone") == "dwall" for z in zones if isinstance(z, dict))
vnet_ok = any(v.get("vnet") == "doomnet" for v in vnets if isinstance(v, dict))
sub_ok = False
for s in subs:
    if isinstance(s, dict) and (s.get("id") == "dwall-10.77.0.0-16" or s.get("subnet") == "10.77.0.0/16"):
        sub_ok = True
print("  SDN zone dwall:             %s" % ("present" if zone_ok else "not found"))
print("  vnet doomnet:               %s" % ("present" if vnet_ok else "not found"))
print("  subnet 10.77.0.0/16")
print("    (id dwall-10.77.0.0-16):  %s" % ("present" if sub_ok or vnet_ok else "not found"))
print("  dashboard address file:     %s  (%s)" % (gw, "present" if os.path.exists(gw) else "not found"))
print("  old vmbr77 file:            %s  (%s)" % (old, "present" if os.path.exists(old) else "not found"))
print("  leftover vmbr77 disabled:   %s  (%s)" % (disabled, "present" if os.path.exists(disabled) else "not found"))
others_z = [z.get("zone") for z in zones if isinstance(z, dict) and z.get("zone") != "dwall"]
others_v = ["%s (zone %s)" % (v.get("vnet"), v.get("zone")) for v in vnets if isinstance(v, dict) and v.get("vnet") != "doomnet"]
print("  NOT touched: vmbr0, /etc/network/interfaces entries this")
print("    setup did not create, and other SDN zones/vnets%s%s" %
      ((": " + ", ".join(others_z)) if others_z else " (none besides dwall)",
       ("; " + ", ".join(others_v)) if others_v else ""))
' "$(pvesh_json /cluster/sdn/zones)" "$(pvesh_json /cluster/sdn/vnets)" \
  "$(pvesh_json /cluster/sdn/vnets/doomnet/subnets)" \
  "$(gw_file)" "$(old_vmbr77_file)" "$(disabled_vmbr77_file)"
}

list_backup_dirs() {
  local parent=$1
  python3 -c '
import os, sys
parent = sys.argv[1]
if not os.path.isdir(parent):
    sys.exit(0)
for name in sorted(os.listdir(parent)):
    if name.startswith("doom-wall-backup-"):
        path = os.path.join(parent, name)
        if os.path.isdir(path):
            print(path)
' "$parent"
}

# Script-made leftover state inside the doom-wall tree only.
list_script_state_files() {
  local tree=$1
  python3 -c '
import os, sys
tree = sys.argv[1]
if not os.path.isdir(tree):
    sys.exit(0)
for dirpath, dirnames, filenames in os.walk(tree):
    dirnames[:] = [d for d in dirnames if d not in (".git",)]
    for name in sorted(filenames):
        if name.endswith(".bak") or name == "add-more-state.json":
            print(os.path.join(dirpath, name))
' "$tree"
}

# $1 = dry (1) or apply (0)
do_uninstall() {
  local dry=${1:-0}
  local list unit gw old disabled parent backups
  list=$(list_tagged_cts)
  unit="${DOOMWALL_SYSTEMD:-/etc/systemd/system}/doomwall-dashboard.service"
  gw=$(gw_file)
  old=$(old_vmbr77_file)
  disabled=$(disabled_vmbr77_file)
  parent=$(dirname "$ROOT")

  echo
  echo "FULL UNINSTALL of the DOOM WALL"
  echo "This removes the game, every container tagged doomwall, the DOOM"
  echo "network setup created, the dashboard service, the doom-wall"
  echo "folders, and all DOOM Wall backups and leftover state"
  echo "(doom-wall-backup-* folders, *.bak files the scripts made,"
  echo "and add-more-state.json). It will NOT touch vmbr0, other guests"
  echo "or VMs, other SDN zones, or the Alpine container template."
  echo

  echo "1) Containers (tag: doomwall) — stopped and deleted"
  if [ -z "$list" ]; then
    echo "  none found"
  else
    print_tagged_plan "$list"
  fi
  echo
  echo "2) DOOM network (SDN zone dwall / vnet doomnet / 10.77.0.0/16)"
  preview_network
  echo
  echo "3) Dashboard service — stopped, disabled, and the unit file removed"
  if [ -e "$unit" ]; then
    echo "  unit file present at $unit"
  else
    echo "  no unit file at $unit (disable will still be attempted)"
  fi
  echo
  echo "4) Game files"
  local loc name ip kind present
  loc=$($DW local-node 2>/dev/null || true)
  while read -r name ip kind; do
    [ -n "$name" ] || continue
    if [ "$kind" = local ]; then
      if [ -d "$ROOT" ]; then
        echo "  $name (this node): $ROOT   — removed last"
      else
        echo "  $name (this node): $ROOT   — not found"
      fi
    else
      present=""
      if [ -n "$ip" ]; then
        present=$(node_ssh "$name" "$ip" 'if [ -d /root/doom-wall ]; then echo yes; else echo no; fi' 2>/dev/null || echo "?")
      fi
      case "$present" in
        yes) echo "  $name: /root/doom-wall" ;;
        no)  echo "  $name: /root/doom-wall not present" ;;
        *)   echo "  $name: could not check /root/doom-wall" ;;
      esac
    fi
  done <<EOF
$(list_cluster_nodes)
EOF
  backups=$(list_backup_dirs "$parent")
  echo
  echo "5) DOOM Wall backups and leftover state — deleted"
  local state_files remote_backs
  state_files=$(list_script_state_files "$ROOT")
  if [ -n "$backups" ] || [ -n "$state_files" ]; then
    echo "  this node:"
    if [ -n "$backups" ]; then
      while IFS= read -r _b; do [ -n "$_b" ] && printf '    %s\n' "$_b"; done <<< "$backups"
    fi
    if [ -n "$state_files" ]; then
      while IFS= read -r _b; do [ -n "$_b" ] && printf '    %s\n' "$_b"; done <<< "$state_files"
    fi
  else
    echo "  this node: none found"
  fi
  while read -r name ip kind; do
    [ -n "$name" ] || continue
    [ "$kind" = remote ] || continue
    if [ -z "$ip" ]; then
      echo "  $name: no IP, could not check backups"
      continue
    fi
    # quoted on purpose: $d/$f must expand on the remote node, not here
    # shellcheck disable=SC2016
    remote_backs=$(node_ssh "$name" "$ip" 'for d in /root/doom-wall-backup-*; do [ -d "$d" ] && echo "$d"; done; for f in /root/doom-wall/proxmox/*.bak /root/doom-wall/proxmox/add-more-state.json; do [ -e "$f" ] && echo "$f"; done; true' 2>/dev/null || true)
    if [ -n "$remote_backs" ]; then
      echo "  $name:"
      while IFS= read -r _b; do [ -n "$_b" ] && printf '    %s\n' "$_b"; done <<< "$remote_backs"
    else
      echo "  $name: none found"
    fi
  done <<EOF
$(list_cluster_nodes)
EOF
  echo
  echo "Left alone: the Alpine container template (if one was downloaded)."
  echo "Only paths matching doom-wall-backup-*, script-made *.bak files,"
  echo "and add-more-state.json are removed as backups — nothing else."

  if [ "$dry" = 1 ]; then
    echo
    echo "Dry run: nothing was deleted or changed."
    return 0
  fi

  echo
  local answer
  answer=$(ask_choice "Type YES (capital letters) to uninstall all of the above: ") || answer=""
  if [ "$answer" != "YES" ]; then
    echo "Cancelled. Nothing was deleted."
    return 0
  fi

  local failed=0 gone=0

  echo
  echo "== 1. Containers =="
  if [ -z "$list" ]; then
    echo "  none to delete"
  else
    echo "Stopping..."
    while read -r id node status; do
      [ -n "$id" ] || continue
      if [ "$status" = running ] || [ "$status" = unknown ]; then
        if [ "$node" = "$loc" ]; then
          pct stop "$id" >/dev/null 2>&1 || true
        else
          ip=$($DW node-ip "$node" 2>/dev/null || true)
          if [ -n "$ip" ]; then
            node_ssh "$node" "$ip" "pct stop $id >/dev/null 2>&1 || true" || \
              pvesh create "/nodes/$node/lxc/$id/status/stop" >/dev/null 2>&1 || true
          else
            pvesh create "/nodes/$node/lxc/$id/status/stop" >/dev/null 2>&1 || true
          fi
        fi
      fi
    done <<EOF
$list
EOF
    echo "Deleting..."
    while read -r id node status; do
      [ -n "$id" ] || continue
      echo "  deleting CT $id on $node"
      if destroy_one "$id" "$node"; then
        gone=$((gone + 1))
      else
        echo "  !! CT $id on $node could not be deleted"
        failed=$((failed + 1))
      fi
    done <<EOF
$list
EOF
    if [ "$failed" -gt 0 ]; then
      echo "Deleted $gone containers ($failed failed)."
    else
      echo "Deleted $gone containers."
    fi
  fi

  echo
  echo "== 2. DOOM network =="
  if pvesh delete "/cluster/sdn/vnets/${VNET_NAME}/subnets/${SUBNET_ID}" >/dev/null 2>&1; then
    echo "  deleted subnet $SUBNET_ID"
  else
    echo "  subnet $SUBNET_ID already gone or could not be deleted"
  fi
  if pvesh delete "/cluster/sdn/vnets/${VNET_NAME}" >/dev/null 2>&1; then
    echo "  deleted vnet $VNET_NAME"
  else
    echo "  vnet $VNET_NAME already gone or could not be deleted"
  fi
  if [ -e "$gw" ]; then
    rm -f "$gw"
    ifreload -a >/dev/null 2>&1 || true
    echo "  removed $gw and reloaded networking (ifreload -a)"
  else
    echo "  no $gw to remove"
  fi
  if pvesh delete "/cluster/sdn/zones/${ZONE_NAME}" >/dev/null 2>&1; then
    echo "  deleted SDN zone $ZONE_NAME"
  else
    echo "  zone $ZONE_NAME already gone or could not be deleted"
  fi
  if pvesh set /cluster/sdn >/dev/null 2>&1; then
    echo "  applied SDN (pvesh set /cluster/sdn) — vmbr0 was not changed"
  else
    echo "  !! could not apply SDN"
    failed=$((failed + 1))
  fi
  if [ -e "$old" ]; then
    ifdown vmbr77 >/dev/null 2>&1 || true
    rm -f "$old"
    echo "  removed old $old (vmbr77)"
  fi
  if [ -e "$disabled" ]; then
    rm -f "$disabled"
    echo "  removed leftover $disabled"
  fi

  echo
  echo "== 3. Dashboard service =="
  systemctl disable --now doomwall-dashboard >/dev/null 2>&1 || true
  if [ -e "$unit" ]; then
    rm -f "$unit"
    systemctl daemon-reload >/dev/null 2>&1 || true
    echo "  disabled and removed $unit"
  else
    echo "  service disabled (no unit file to remove)"
  fi

  echo
  echo "== 4. DOOM Wall backups and leftover state =="
  if [ -n "$backups" ]; then
    while IFS= read -r _b; do
      [ -n "$_b" ] || continue
      rm -rf "$_b"
      echo "  removed $_b"
    done <<< "$backups"
  fi
  if [ -n "$state_files" ]; then
    while IFS= read -r _b; do
      [ -n "$_b" ] || continue
      rm -f "$_b"
      echo "  removed $_b"
    done <<< "$state_files"
  fi
  if [ -z "$backups" ] && [ -z "$state_files" ]; then
    echo "  this node: nothing to remove"
  fi
  while read -r name ip kind; do
    [ -n "$name" ] || continue
    [ "$kind" = remote ] || continue
    if [ -z "$ip" ]; then
      echo "  $name: no IP, skipped backups"
      continue
    fi
    # quoted on purpose: $d/$f must expand on the remote node, not here
    # shellcheck disable=SC2016
    if node_ssh "$name" "$ip" 'for d in /root/doom-wall-backup-*; do [ -d "$d" ] && rm -rf "$d" && echo "removed $d"; done; for f in /root/doom-wall/proxmox/*.bak /root/doom-wall/proxmox/add-more-state.json; do [ -e "$f" ] && rm -f "$f" && echo "removed $f"; done; true'; then
      :
    else
      echo "  !! $name: could not remove backups"
      failed=$((failed + 1))
    fi
  done <<EOF
$(list_cluster_nodes)
EOF

  echo
  echo "== 5. Game files on other nodes =="
  while read -r name ip kind; do
    [ -n "$name" ] || continue
    [ "$kind" = remote ] || continue
    if [ -z "$ip" ]; then
      echo "  $name: no IP, skipped"
      continue
    fi
    if node_ssh "$name" "$ip" 'if [ -d /root/doom-wall ]; then rm -rf /root/doom-wall; echo "removed /root/doom-wall"; else echo "absent"; fi'; then
      :
    else
      echo "  !! $name: could not remove /root/doom-wall"
      failed=$((failed + 1))
    fi
  done <<EOF
$(list_cluster_nodes)
EOF

  echo
  echo "Summary:"
  echo "  containers deleted: $gone"
  echo "  DOOM network (dwall / doomnet / 10.77.0.0/16) removed; vmbr0 not touched"
  echo "  dashboard service removed"
  echo "  backups, script-made .bak files, and add-more-state.json removed"
  echo "  game folders on other nodes removed"
  echo "  Alpine container template left in place (if any)"

  if [ "$failed" -gt 0 ]; then
    echo
    echo "!! Some steps failed ($failed). The local game folder was NOT deleted,"
    echo "   so you can run uninstall again. Path: $ROOT"
    return 1
  fi

  echo
  echo "== 6. Local game folder (last) =="
  if [ ! -d "$ROOT" ]; then
    echo "  $ROOT already gone"
    echo "Uninstall finished."
    return 0
  fi
  # Delete the running tree from a tiny helper so this script is not
  # unlinked while bash is still reading it.
  local finish
  finish=$(mktemp /tmp/doomwall-finish-uninstall.XXXXXX)
  cat > "$finish" <<'FINISH'
#!/bin/bash
ROOT=$1
if [ -d "$ROOT" ]; then
  rm -rf "$ROOT"
  if [ -d "$ROOT" ]; then
    echo "!! could not remove $ROOT"
    rm -f "$0"
    exit 1
  fi
  echo "  removed $ROOT"
fi
echo
echo "Uninstall finished."
echo "Left alone: the Alpine container template (if any)."
rm -f "$0"
FINISH
  chmod +x "$finish"
  exec /bin/bash "$finish" "$ROOT"
}

# Back-compat name used by older docs / tests
do_remove_all() { do_uninstall "$@"; }

removal_menu() {
  while true; do
    echo
    echo "------------------------------------------------"
    echo " Removal"
    echo "------------------------------------------------"
    echo "  1) Full uninstall"
    echo "     (game, all doomwall containers, DOOM network, dashboard)"
    echo "  2) Dry-run: list what a full uninstall would remove"
    echo "  3) Remove only the containers added by add-more.sh"
    echo "  0) Back"
    echo
    local c
    c=$(ask_choice "Choice: ") || return 0
    case "$c" in
      1) do_uninstall 0; pause ;;
      2) do_uninstall 1; pause ;;
      3) do_remove_added; pause ;;
      0) return 0 ;;
      *) echo "Please enter one of the numbers listed." ;;
    esac
  done
}

show_menu() {
  echo
  echo "================================================"
  echo " DOOM WALL"
  echo "================================================"
  echo "  1) First-time setup / build the wall"
  echo "  2) Status"
  echo "  3) Add more containers"
  echo "  4) Restart dashboard"
  echo "  5) Removal"
  echo "  0) Quit"
  echo
}

menu_loop() {
  while true; do
    show_menu
    local c
    c=$(ask_choice "Choice: ") || exit 0
    case "$c" in
      1) do_setup; pause ;;
      2) do_status; pause ;;
      3) do_add; pause ;;
      4) do_restart_dashboard; pause ;;
      5) removal_menu ;;
      0) echo "Bye."; exit 0 ;;
      *) echo "Please enter one of the numbers listed." ;;
    esac
  done
}

# ---- dispatch --------------------------------------------------------------

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  usage
  exit 0
fi

need_root_pve

cmd=${1:-}
if [ -z "$cmd" ]; then
  menu_loop
  exit 0
fi
shift || true
case "$cmd" in
  setup) do_setup "$@" ;;
  status|--status|-s) do_status ;;
  add|--add) do_add "$@" ;;
  restart-dashboard|--restart-dashboard) do_restart_dashboard ;;
  remove-added|--remove-added) do_remove_added ;;
  uninstall|--uninstall|remove-all|--remove-all)
    if [ "${1:-}" = "--dry-run" ] || [ "${1:-}" = "-n" ]; then
      do_uninstall 1
    else
      do_uninstall 0
    fi
    ;;
  *)
    echo "Unknown command: $cmd  (try --help)"
    exit 1
    ;;
esac
