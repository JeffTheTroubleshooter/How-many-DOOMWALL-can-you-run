#!/bin/bash
# Pushes the newest game program + settings (DIFFICULTY ...) from doomwall.conf
# into the EXISTING running DOOM containers on THIS node and restarts the game in them.
# Does not create, start, stop or delete any container. Stopped ones are skipped.
#   lib/update-containers.sh             all running DOOM containers on this node
#   lib/update-containers.sh 302 303     only these
source "$(dirname "$0")/common.sh"; need_root_pve
NODE=$($DW local-node)
BIN="$ROOT/container/bin/doomwall"; [ -x "$BIN" ] || die "missing $BIN"
TMPCONF=$(mktemp)
ONLY=" $* "
our_containers "$NODE" | while read -r id _ status; do
  [ -n "$1" ] && [[ "$ONLY" != *" $id "* ]] && continue
  if [ "$status" != running ]; then echo "CT $id is stopped - skipped (start it, then run this again)"; continue; fi
  pct exec $id -- rc-service doomwall stop >/dev/null 2>&1 </dev/null
  pct push $id "$BIN" /usr/local/bin/doomwall --perms 0755
  pct push $id "$ROOT/container/alpine/doomwall.initd" /etc/init.d/doomwall --perms 0755
  cat > "$TMPCONF" <<CONF
DOOMWALL_ID="$id"
DOOMWALL_PORT="$(cfg GAME_PORT)"
DOOMWALL_SKILL="$(cfg DIFFICULTY)"
DOOMWALL_RESPAWN="0"
DOOMWALL_EXTRA="$(cfg EXTRA_ARGS)"
CONF
  pct push $id "$TMPCONF" /etc/conf.d/doomwall --perms 0644
  pct exec $id -- rc-service doomwall start >/dev/null 2>&1 </dev/null && echo "CT $id updated and restarted"
done
rm -f "$TMPCONF"
