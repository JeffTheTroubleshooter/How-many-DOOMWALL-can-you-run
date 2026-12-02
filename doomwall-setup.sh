#!/bin/bash
# DOOM WALL one-stop setup. Run as root on any Proxmox node, in this folder.
#   ./doomwall-setup.sh             asks how many containers, checks resources, asks you to type YES
#   ./doomwall-setup.sh --dry-run   shows everything it WOULD do, changes nothing
#   ./doomwall-setup.sh --uninstall removes only DOOM WALL containers + network (type YES)
cd "$(dirname "$0")" && exec python3 proxmox/setup.py "$@"
