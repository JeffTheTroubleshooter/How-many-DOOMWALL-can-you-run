#!/bin/sh
# Runs INSIDE a fresh Alpine container (the Proxmox script pushes the files first).
# Expects: /usr/local/bin/doomwall, /opt/doomwall/game.wad, /etc/init.d/doomwall, /etc/conf.d/doomwall
set -e
chmod 0755 /usr/local/bin/doomwall /etc/init.d/doomwall
chmod 0644 /opt/doomwall/game.wad /etc/conf.d/doomwall
addgroup -S doom 2>/dev/null || true
adduser -S -D -H -G doom -s /sbin/nologin doom 2>/dev/null || true
mkdir -p /var/lib/doomwall && chown doom:doom /var/lib/doomwall
rc-update add doomwall default >/dev/null 2>&1 || true
rc-service doomwall restart >/dev/null 2>&1 || rc-service doomwall start
echo "doomwall installed and running"
