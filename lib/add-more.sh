#!/bin/bash
# Add N more DOOM WALL containers (same template, tag, network, and game as the existing wall)
# and register them so the live dashboard grows by itself. Run on a Proxmox node.
#
#   ./add-more.sh 50                 create 50 more, start them, add them to the wall
#   ./add-more.sh --dry-run 50       show the plan only (node, IDs, estimated CPU and RAM)
#   ./add-more.sh --remove-added     delete ONLY the containers this script created (type YES)
#
# It never touches a non-doomwall guest or vmbr0. Nothing is deleted unless you run
# --remove-added and type YES.
source "$(dirname "$0")/common.sh"; need_root_pve
case "${1:-}" in -h|--help|--remove-added|--undo|--remove) ;; *) wall_ready || exit 1 ;; esac
export HERE ROOT DW
exec python3 "$HERE/add-more.py" "$@"
