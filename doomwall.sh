#!/bin/bash
# The only thing you need to run. Interactive menu for the DOOM WALL; run as root on a Proxmox node:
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
source "$(dirname "$0")/lib/common.sh"   # sets HERE (lib/) and ROOT (this folder)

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

# ---- actions ---------------------------------------------------------------

do_setup() {
  echo
  echo "Starting first-time setup."
  echo "It will look at the cluster, ask how many containers, and require YES before changing anything."
  echo "vmbr0 is never changed."
  echo
  python3 "$HERE/setup.py" "$@"
}

do_status() {
  echo
  "$HERE/status.sh" || true
  echo
  echo "Dashboard: $(dashboard_url)"
  echo "Service:   doomwall-dashboard  (systemd)"
  round_note
  local out
  out=$($DW check-wall 2>&1) || true
  case "$out" in *FATAL*|*UNIT-MISSING*) echo; echo "Problems found:"; echo "$out" | sed -e 's/^FATAL /  !! /' -e 's/^UNIT-MISSING /  !! dashboard service missing: /'
    echo "  Add more / Restart dashboard will refuse until option 1 (First-time setup) has been run." ;; esac
}

do_add() {
  local n="" dry=0 a
  wall_ready || return 1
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
  wall_ready || return 1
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
# One implementation only: the standalone uninstall.sh in this folder (works without the rest,
# so it can also be copied to /root and run on its own). It shows the plan, asks for YES,
# destroys every doomwall container on every node, VERIFIES none are left (and stops if any
# are), then removes the network, dashboard service, backups, and the game folders.
do_uninstall() {
  local dry=${1:-0} rc=0
  if [ "$dry" = 1 ]; then
    DOOMWALL_TREE="$ROOT" bash "$ROOT/uninstall.sh" --dry-run || rc=$?
  else
    DOOMWALL_TREE="$ROOT" bash "$ROOT/uninstall.sh" || rc=$?
    # After a finished uninstall this folder is gone: leave the menu.
    [ -d "$ROOT" ] || exit "$rc"
  fi
  return "$rc"
}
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
