#!/bin/bash
# Stops DOOM WALL containers (nothing is deleted).   ./stop-containers.sh        (all nodes)
#                                                    ./stop-containers.sh pve2   (one node)
source "$(dirname "$0")/common.sh"; need_root_pve
our_containers "${1:-all}" | while read id node status; do
  if [ "$status" != running ]; then echo "CT $id ($node) already stopped"; continue; fi
  echo "stopping CT $id on $node"; pvesh create /nodes/$node/lxc/$id/status/stop >/dev/null || echo "!! $id failed"
done
echo "Done."
