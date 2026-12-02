#!/bin/bash
# Finds every DOOM WALL container in the cluster (number, node, IP) and writes
# dashboard/containers.json for the web page. Run it after creating/starting containers.
source "$(dirname "$0")/common.sh"; need_root_pve
$DW dashboard-list
