#!/bin/bash
# Interactive menu for the DOOM WALL. Run as root on a Proxmox node:
#   ./doomwall.sh
#
# Optional non-interactive shortcuts (same actions as the numbered menu):
#   ./doomwall.sh setup [--dry-run ...]
#   ./doomwall.sh status
#   ./doomwall.sh add 50 [--dry-run]
#   ./doomwall.sh round endless|lbs
#   ./doomwall.sh restart-dashboard
#   ./doomwall.sh remove-added
#   ./doomwall.sh remove-all [--dry-run]
#   ./doomwall.sh --help
#
# It never touches a non-doomwall guest or vmbr0 / the cluster network.
source "$(dirname "$0")/common.sh"

trap 'echo; echo "Interrupted. Nothing extra was changed."; exit 130' INT

usage() {
  sed -n '2,15p' "$0"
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

do_round() {
  local m
  m=${1:-}
  if [ -z "$m" ]; then
    echo
    echo "  1) Endless            (dead bots reboot, the wall never ends)"
    echo "  2) Last Bot Standing  (default; one winner)"
    echo "  0) Back"
    echo
    m=$(ask_choice "Choice: ") || return 0
  fi
  case "$m" in
    1|endless|Endless|--endless) "$HERE/new-round.sh" --endless ;;
    2|lbs|LBS|--lbs|last|standing) "$HERE/new-round.sh" ;;
    0|"") return 0 ;;
    *) echo "Please enter 1, 2, or 0." ;;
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

# $1 = dry (1) or apply (0)
do_remove_all() {
  local dry=${1:-0}
  local list
  list=$(list_tagged_cts)
  echo
  echo "WHOLE DOOM WALL removal"
  echo "Only containers tagged \"doomwall\" are listed. Other guests, VMs,"
  echo "and the network (including vmbr0) will NOT be touched."
  echo
  if [ -z "$list" ]; then
    echo "No doomwall-tagged containers found."
  else
    echo "These containers would be STOPPED and DELETED:"
    echo
    print_tagged_plan "$list"
  fi
  local unit="${DOOMWALL_SYSTEMD:-/etc/systemd/system}/doomwall-dashboard.service"
  echo
  if [ -e "$unit" ]; then
    echo "Dashboard service: unit file present at $unit (optional to disable/remove)."
  else
    echo "Dashboard service: no unit file at $unit."
  fi
  if [ "$dry" = 1 ]; then
    echo
    echo "Dry run: nothing was deleted or changed."
    echo "(If you run the real removal you will be asked whether to also"
    echo " disable and remove the dashboard service, then to type YES.)"
    return 0
  fi

  local do_svc=0 s
  s=$(ask_choice "Also disable and remove the doomwall-dashboard service? [y/N] ") || return 0
  case "$s" in y|Y|yes|YES) do_svc=1 ;; esac
  if [ "$do_svc" = 1 ]; then
    echo "Will also: systemctl disable --now doomwall-dashboard, and remove the unit file if present."
  else
    echo "The dashboard service will be left as it is."
  fi
  if [ -z "$list" ] && [ "$do_svc" != 1 ]; then
    echo "Nothing to do."
    return 0
  fi
  echo
  local answer
  answer=$(ask_choice "Type YES (capital letters) to delete them: ") || answer=""
  if [ "$answer" != "YES" ]; then
    echo "Cancelled. Nothing was deleted."
    return 0
  fi

  if [ -n "$list" ]; then
    # stop first, then destroy, node by node
    local id node status loc
    loc=$($DW local-node 2>/dev/null || true)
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
    local gone=0 failed=0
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

  if [ "$do_svc" = 1 ]; then
    systemctl disable --now doomwall-dashboard >/dev/null 2>&1 || true
    if [ -e "$unit" ]; then
      rm -f "$unit"
      systemctl daemon-reload >/dev/null 2>&1 || true
      echo "Removed $unit"
    else
      echo "Dashboard service disabled (no unit file to remove)."
    fi
  else
    # wall is gone; refresh the list so an open tab goes empty
    "$HERE/make-dashboard-list.sh" >/dev/null 2>&1 || true
  fi
  # those added IDs no longer exist
  rm -f "$HERE/add-more-state.json"
  echo "Done. Network config (including vmbr0) was not changed."
}

removal_menu() {
  while true; do
    echo
    echo "------------------------------------------------"
    echo " Removal"
    echo "------------------------------------------------"
    echo "  1) Remove only the containers added by add-more.sh"
    echo "  2) Remove the WHOLE DOOM Wall"
    echo "     (every container tagged doomwall; not other guests; not the network)"
    echo "  3) Dry-run: list what a whole-wall removal would delete"
    echo "  0) Back"
    echo
    local c
    c=$(ask_choice "Choice: ") || return 0
    case "$c" in
      1) do_remove_added; pause ;;
      2) do_remove_all 0; pause ;;
      3) do_remove_all 1; pause ;;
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
  echo "  4) Start a round"
  echo "  5) Restart dashboard"
  echo "  6) Removal"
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
      4) do_round; pause ;;
      5) do_restart_dashboard; pause ;;
      6) removal_menu ;;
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
  round|--round) do_round "$@" ;;
  restart-dashboard|--restart-dashboard) do_restart_dashboard ;;
  remove-added|--remove-added) do_remove_added ;;
  remove-all|--remove-all)
    if [ "${1:-}" = "--dry-run" ] || [ "${1:-}" = "-n" ]; then
      do_remove_all 1
    else
      do_remove_all 0
    fi
    ;;
  *)
    echo "Unknown command: $cmd  (try --help)"
    exit 1
    ;;
esac
