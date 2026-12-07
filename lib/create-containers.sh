#!/bin/bash
# Creates the DOOM containers on THIS Proxmox node (or on every node with "all").
#
#   ./create-containers.sh            all containers for this node (its range in config/doomwall.conf)
#   ./create-containers.sh 5          only the first 5 (good first test)
#   ./create-containers.sh all        every node in the cluster (copies this folder to the other nodes)
#   ./create-containers.sh all 5      first 5 on every node
#
# It never touches a VM/container it did not create: existing numbers are skipped.
source "$(dirname "$0")/common.sh"
need_root_pve

if [ "$1" = "all" ]; then
  COUNT=$2
  LOCAL=$($DW local-node)
  for node in $($DW nodes); do
    echo "================ $node ================"
    if [ "$node" = "$LOCAL" ]; then
      "$HERE/create-containers.sh" $COUNT || echo "!! $node had problems"
    else
      ip=$($DW node-ip "$node"); [ -n "$ip" ] || { echo "!! can't find IP of node $node, skipping"; continue; }
      echo "Copying the doom-wall folder to $node ($ip)..."
      tar -C "$ROOT" -cz --exclude=./vendor --exclude=./container/objs --exclude=./.local-test --exclude=./screens --exclude=./package --exclude=./dashboard/containers.json . \
        | node_ssh "$node" "$ip" 'mkdir -p /root/doom-wall && tar -C /root/doom-wall -xz' \
        || { echo "!! could not copy to $node"; continue; }
      node_ssh "$node" "$ip" "/root/doom-wall/lib/create-containers.sh $COUNT" || echo "!! $node had problems"
    fi
  done
  echo; echo "All nodes done. Next: ./make-dashboard-list.sh"
  exit 0
fi

NODE=$($DW local-node)
IDSTXT=$($DW ids "$NODE") || exit 1
read -r -a IDS <<<"$IDSTXT"
COUNT=${1:-${#IDS[@]}}
[[ "$COUNT" =~ ^[0-9]+$ ]] || die "the number of containers must be a number"
[ "$COUNT" -gt ${#IDS[@]} ] && COUNT=${#IDS[@]}
WANTED=("${IDS[@]:0:$COUNT}")

BIN="$ROOT/container/bin/doomwall"
WADFILE="$ROOT/wads/$(cfg WAD)"
[ -x "$BIN" ] || die "missing $BIN (the game program). Run container/build.sh on any Linux PC, or copy bin/doomwall here."
if [ ! -f "$WADFILE" ]; then "$ROOT/wads/get-freedoom.sh" || die "missing $WADFILE"; fi

TS=$(cfg TEMPLATE_STORAGE); RS=$(cfg ROOTFS_STORAGE)
ARCH=$(dpkg --print-architecture 2>/dev/null || echo amd64)   # never pick an arm64 template on a PC
TEMPLATE=$(pveam list "$TS" 2>/dev/null | awk -v a="_${ARCH}." '/alpine-.*-default/ && index($1, a) {print $1}' | sort -V | tail -1)
if [ -z "$TEMPLATE" ]; then
  echo "Downloading the Alpine Linux template (one time, about 3 MB)..."
  pveam update >/dev/null
  T=$(pveam available --section system | awk -v a="_${ARCH}." '/alpine-.*-default/ && index($2, a) {print $2}' | sort -V | tail -1)
  [ -n "$T" ] || die "no Alpine template found by pveam"
  pveam download "$TS" "$T" || die "template download failed"
  TEMPLATE="$TS:vztmpl/$T"
fi
echo "Node $NODE: containers ${WANTED[0]} to ${WANTED[-1]} ($COUNT), template $TEMPLATE"

TMPCONF=$(mktemp)
made=0
for id in "${WANTED[@]}"; do
  read wnode wkind wwho < <($DW where $id)
  if [ -n "$wnode" ]; then
    if [ "$wwho" = "ours" ]; then echo "CT $id already exists (DOOM WALL) - skipping"; else
      echo "!! number $id is already used by something else ($wkind on $wnode) - NOT touching it"; fi
    continue
  fi
  echo "--- creating CT $id ---"
  pct create $id "$TEMPLATE" --hostname doom-$id --ostype alpine --unprivileged 1 \
     --cores "$(cfg CORES)" --memory "$(cfg MEMORY_MB)" --swap "$(cfg SWAP_MB)" \
     --rootfs "$RS:$(cfg DISK_GB)" --net0 "$($DW netcfg $id)" \
     --tags doomwall --description "DOOM WALL game container - created by doom-wall scripts" \
     --onboot 1 >/dev/null || { echo "!! pct create $id failed"; continue; }
  pct start $id || { echo "!! could not start $id"; continue; }
  for _ in $(seq 1 30); do pct exec $id -- true 2>/dev/null && break; sleep 1; done
  pct exec $id -- mkdir -p /opt/doomwall /usr/local/bin /etc/conf.d
  pct push $id "$BIN" /usr/local/bin/doomwall --perms 0755
  pct push $id "$WADFILE" /opt/doomwall/game.wad --perms 0644
  pct push $id "$ROOT/container/alpine/doomwall.initd" /etc/init.d/doomwall --perms 0755
  cat > "$TMPCONF" <<CONF
DOOMWALL_ID="$id"
DOOMWALL_PORT="$(cfg GAME_PORT)"
DOOMWALL_SKILL="$(cfg DIFFICULTY)"
DOOMWALL_RESPAWN="0"
DOOMWALL_EXTRA="$(cfg EXTRA_ARGS)"
CONF
  pct push $id "$TMPCONF" /etc/conf.d/doomwall --perms 0644
  pct push $id "$ROOT/container/alpine/setup-inside.sh" /root/setup-inside.sh --perms 0755
  pct exec $id -- /bin/sh /root/setup-inside.sh || echo "!! setup inside $id failed"
  made=$((made + 1))
done
rm -f "$TMPCONF"
echo
echo "Done on $NODE: $made new containers. Next: ./make-dashboard-list.sh"
