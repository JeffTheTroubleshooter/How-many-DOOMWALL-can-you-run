#!/bin/bash
# DELETES DOOM WALL containers for good (the end-of-video "delete all 100" moment).
#   ./destroy-containers.sh        (all nodes)
#   ./destroy-containers.sh pve2   (one node)
# Only containers that these scripts created (tag "doomwall" AND a number from
# doomwall.conf) are ever listed. You must type YES to go ahead.
source "$(dirname "$0")/common.sh"; need_root_pve
LIST=$(our_containers "${1:-all}")
if [ -z "$LIST" ]; then echo "No DOOM WALL containers found. Nothing to delete."; exit 0; fi
echo "These DOOM WALL containers will be STOPPED and DELETED (disks too):"
echo
echo "$LIST" | awk '{printf "   CT %-5s on %-10s (%s)\n", $1, $2, $3}'
echo
echo "Total: $(echo "$LIST" | wc -l) containers. Nothing else will be touched."
read -r -p "Type YES (capital letters) to delete them: " answer
[ "$answer" = "YES" ] || { echo "Cancelled. Nothing was deleted."; exit 0; }
echo "$LIST" | while read id node status; do
  if [ "$status" = running ]; then pvesh create /nodes/$node/lxc/$id/status/stop >/dev/null 2>&1; fi
done
sleep 2
echo "$LIST" | while read id node status; do
  echo "deleting CT $id on $node"
  for try in 1 2 3 4 5; do
    pvesh delete /nodes/$node/lxc/$id --purge 1 >/dev/null 2>&1 && break
    sleep 2
  done
done
echo "Done. Remaining DOOM WALL containers: $(our_containers all | wc -l)"
