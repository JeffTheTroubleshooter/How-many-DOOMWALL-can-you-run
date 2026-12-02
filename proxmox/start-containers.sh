#!/bin/bash
# Starts DOOM WALL containers.   ./start-containers.sh        (all nodes)
#                                ./start-containers.sh pve2   (one node)
source "$(dirname "$0")/common.sh"; need_root_pve
our_containers "${1:-all}" | while read id node status; do
  if [ "$status" = running ]; then echo "CT $id ($node) already running"; continue; fi
  echo "starting CT $id on $node"; pvesh create /nodes/$node/lxc/$id/status/start >/dev/null || echo "!! $id failed"
  sleep 0.3
done
echo "Done."
