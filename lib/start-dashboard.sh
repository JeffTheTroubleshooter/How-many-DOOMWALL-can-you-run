#!/bin/bash
# Starts the DOOM WALL web page.  Works on a Proxmox node or any Linux PC with python3.
#   lib/start-dashboard.sh                    uses dashboard/containers.json
#   lib/start-dashboard.sh --scan 192.168.1.101-192.168.1.200   also finds games by scanning
cd "$(dirname "$0")/.." || exit 1
PORT=$(python3 lib/dw.py get DASHBOARD_PORT 2>/dev/null); PORT=${PORT:-8080}
IP=$(hostname -I 2>/dev/null | awk '{print $1}')
echo "DOOM WALL dashboard: open  http://${IP:-localhost}:$PORT  in your browser (Ctrl+C to stop)"
exec python3 dashboard/server.py --port "$PORT" "$@"
