#!/bin/bash
# DOOM WALL full uninstall. SELF-CONTAINED: needs nothing from /root/doom-wall, so it still
# works when the game folder, dashboard, or network are already gone (safe to re-run).
# Run as root on any Proxmox node of the cluster:
#
#   ./doomwall-uninstall.sh --dry-run     show exactly what would be removed, change nothing
#   ./doomwall-uninstall.sh               show the same list, then ask you to type YES
#
# What it removes, in this order (it stops if a step fails; nothing later runs):
#   1. every container tagged "doomwall", on every node (stop, then destroy --purge)
#      -> it then re-checks every node and STOPS HERE if any tagged container is left
#   2. the DOOM network setup created: SDN subnet dwall-10.77.0.0-16, vnet doomnet,
#      zone dwall, the dashboard address file doomwall-gw, old vmbr77 leftovers, and a
#      leftover doomnet interface that has no ports
#   3. the doomwall-dashboard systemd service
#   4. DOOM Wall backups on every node: /root/doom-wall-backup-*
#   5. the game folder /root/doom-wall on the other nodes, then on this node (last)
# It NEVER touches: vmbr0, other guests/VMs (no doomwall tag), other SDN zones/vnets,
# the Alpine container template, or any other file or folder.
PVE=${DOOMWALL_PVE:-/etc/pve}
NETD=${DOOMWALL_NETD:-/etc/network/interfaces.d}
SYSTEMD=${DOOMWALL_SYSTEMD:-/etc/systemd/system}
SYSNET=${DOOMWALL_SYSNET:-/sys/class/net}
TREE=${DOOMWALL_TREE:-/root/doom-wall}
PARENT=$(dirname "$TREE")
ZONE=dwall VNET=doomnet SUBNET_ID=dwall-10.77.0.0-16
UNIT="$SYSTEMD/doomwall-dashboard.service"
GW_FILE="$NETD/doomwall-gw"
OLD_VMBR77="$NETD/doomwall"
OLD_VMBR77_OFF="$(dirname "$NETD")/doomwall-vmbr77.disabled"

DRY=0
case "${1:-}" in
  --dry-run|-n) DRY=1 ;;
  -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
  "") ;;
  *) echo "unknown option $1 (try --help)"; exit 1 ;;
esac
die() { echo "ERROR: $*" >&2; exit 1; }
if [ -z "$DOOMWALL_TEST" ]; then
  [ "$(id -u)" = 0 ] || die "run this as root in a Proxmox node's Shell."
  if ! command -v pct >/dev/null || ! command -v pvesh >/dev/null; then die "this must run on a Proxmox node."; fi
  [ "$(basename "$TREE")" = doom-wall ] || die "unexpected game folder $TREE"
fi
case "$TREE" in ""|"/"|"/root") die "refusing to use game folder '$TREE'" ;; esac
trap 'echo; echo "Interrupted. Re-run this script to continue (it is safe to re-run)."; exit 130' INT

# ---- talking to nodes ------------------------------------------------------
# Every ssh call here has -n (or is fed its input explicitly), so it can never swallow the
# input of a surrounding loop. That was the bug in the first uninstall.
node_run() {   # node ip kind "command string"
  if [ "$3" = local ]; then bash -c "$4" </dev/null
  else ssh -n -o BatchMode=yes -o ConnectTimeout=8 -o HostKeyAlias="$1" \
           -o UserKnownHostsFile="$PVE/nodes/$1/ssh_known_hosts" root@"$2" "$4"; fi
}
tree_for() { if [ "$1" = local ]; then echo "$TREE"; else echo /root/doom-wall; fi; }
parent_for() { if [ "$1" = local ]; then echo "$PARENT"; else echo /root; fi; }
sysnet_for() { if [ "$1" = local ]; then echo "$SYSNET"; else echo /sys/class/net; fi; }
fill() { local t=$1; t=${t//@TREE@/$2}; t=${t//@PARENT@/$3}; t=${t//@SYS@/$4}; printf '%s' "$t"; }
# Command templates. $d / $n are meant to expand on the node that runs them.
# shellcheck disable=SC2016
LIST_TPL='for d in "@PARENT@/doom-wall-backup-"*; do [ -d "$d" ] && echo "B:$d"; done; if [ -d "@TREE@" ]; then echo "T:@TREE@"; find "@TREE@" -type f \( -name "*.bak" -o -name add-more-state.json \) -print 2>/dev/null | sed "s/^/S:/"; fi; true'
# shellcheck disable=SC2016
RM_BACKUPS_TPL='for d in "@PARENT@/doom-wall-backup-"*; do [ -d "$d" ] && rm -rf -- "$d" && echo "removed $d"; done; true'
RM_TREE_TPL='if [ -d "@TREE@" ]; then rm -rf -- "@TREE@"; if [ -d "@TREE@" ]; then echo "FAILED @TREE@"; else echo "removed @TREE@"; fi; else echo "already gone @TREE@"; fi'
# shellcheck disable=SC2016
STALE_TPL='if [ -e "@SYS@/doomnet" ]; then n=$(ls "@SYS@/doomnet/brif" 2>/dev/null | wc -l); echo "present ports=$n"; else echo absent; fi'
# shellcheck disable=SC2016
STALE_RM_TPL='n=$(ls "@SYS@/doomnet/brif" 2>/dev/null | wc -l); if [ "$n" -eq 0 ]; then ip link delete doomnet 2>&1; ip link delete vxlan_doomnet >/dev/null 2>&1; echo "deleted stale doomnet"; else echo "doomnet still has $n ports, left alone"; fi'

# ---- container worker: runs ON a node (piped to bash -s), one id per argument ----
read -r -d '' WORKER <<'WORKER_END'
destroy_one() {
  local id=$1 cfg out out2 rc
  cfg=$(pct config "$id" 2>&1); rc=$?
  if [ $rc -ne 0 ]; then
    if pct status "$id" >/dev/null 2>&1; then echo "FAIL $id: cannot read its config: $cfg"; else echo "GONE $id (already removed)"; fi
    return 0
  fi
  if ! printf '%s\n' "$cfg" | sed -n 's/^tags: *//p' | tr ',; ' '\n\n\n' | grep -qx doomwall; then
    echo "SKIP $id: not tagged doomwall - not touched"; return 0
  fi
  if printf '%s\n' "$cfg" | grep -q '^lock:'; then pct unlock "$id" >/dev/null 2>&1; fi
  if pct status "$id" 2>&1 | grep -q running; then
    if ! out=$(timeout 180 pct stop "$id" 2>&1); then
      echo "WARN $id: stop failed ($out); unlocking and retrying"
      pct unlock "$id" >/dev/null 2>&1
      out=$(timeout 180 pct stop "$id" 2>&1) || echo "WARN $id: second stop failed ($out)"
    fi
  fi
  if ! out=$(pct destroy "$id" --purge 1 2>&1); then
    echo "WARN $id: destroy failed ($out); unlocking and forcing"
    pct unlock "$id" >/dev/null 2>&1
    out2=$(pct destroy "$id" --purge 1 --force 1 2>&1) || true
  fi
  if pct status "$id" >/dev/null 2>&1; then echo "FAIL $id: still exists after destroy: ${out2:-$out}"; else echo "OK $id"; fi
}
export -f destroy_one
printf '%s\n' "$@" | xargs -P 4 -I{} bash -c 'destroy_one "$1"' _ {}
WORKER_END

# ---- inventory -------------------------------------------------------------
list_nodes() {   # name ip local|remote online|offline
  pvesh get /cluster/status --output-format json 2>/dev/null | python3 -c '
import json, os, sys
try: rows = json.load(sys.stdin)
except Exception: rows = []
loc = os.environ.get("DOOMWALL_NODE") or os.uname().nodename.split(".")[0]
for x in rows:
    if x.get("type") != "node": continue
    n = x.get("name") or ""
    print(n, x.get("ip") or "-", "local" if (x.get("local") or n == loc) else "remote", "online" if x.get("online") else "offline")
'
}
list_cts() {     # id node status   (tag read from each config file; exact tag match)
  local res
  res=$(pvesh get /cluster/resources --type vm --output-format json 2>/dev/null)
  python3 - "$PVE" "$res" <<'PY'
import json, os, re, sys
pve = sys.argv[1]
try: res = json.loads(sys.argv[2] or "[]") or []
except Exception: res = []
st = {(r.get("node"), int(r["vmid"])): r.get("status") or "unknown" for r in res if r.get("type") == "lxc" and r.get("vmid")}
out = []
nd = os.path.join(pve, "nodes")
for node in sorted(os.listdir(nd)) if os.path.isdir(nd) else []:
    d = os.path.join(nd, node, "lxc")
    for fn in sorted(os.listdir(d)) if os.path.isdir(d) else []:
        if not fn.endswith(".conf"): continue
        try: text = open(os.path.join(d, fn)).read()
        except OSError: continue
        tags = ""
        for line in text.splitlines():
            if line.startswith("tags:"): tags = line[5:]; break
            if line.startswith("["): break
        if "doomwall" not in re.split(r"[;, ]+", tags.strip()): continue
        vid = int(fn[:-5]); out.append((node, vid, st.get((node, vid), "unknown")))
for node, vid, s in sorted(out): print(vid, node, s)
PY
}
sdn_json() {  # prints: zone=yes|no vnet=yes|no subnet=yes|no others=<other zones/vnets>
  local z v s
  z=$(pvesh get /cluster/sdn/zones --output-format json 2>/dev/null); v=$(pvesh get /cluster/sdn/vnets --output-format json 2>/dev/null)
  s=$(pvesh get /cluster/sdn/vnets/$VNET/subnets --output-format json 2>/dev/null)
  python3 - "${z:-[]}" "${v:-[]}" "${s:-[]}" <<'PY'
import json, sys
def j(a):
    try: return json.loads(a) or []
    except Exception: return []
z, v, s = j(sys.argv[1]), j(sys.argv[2]), j(sys.argv[3])
zy = any(isinstance(x, dict) and x.get("zone") == "dwall" for x in z)
vy = any(isinstance(x, dict) and x.get("vnet") == "doomnet" for x in v)
sy = any(isinstance(x, dict) and (x.get("id") == "dwall-10.77.0.0-16" or x.get("subnet") == "10.77.0.0/16") for x in s)
oz = [x.get("zone") for x in z if isinstance(x, dict) and x.get("zone") != "dwall"]
ov = [x.get("vnet") for x in v if isinstance(x, dict) and x.get("vnet") != "doomnet"]
print("zone=%s vnet=%s subnet=%s others=%s" % ("yes" if zy else "no", "yes" if vy else "no", "yes" if sy else "no",
      ",".join([str(a) for a in oz + ov]) or "none"))
PY
}
print_plan() {   # reads "id node status" lines on stdin
  python3 -c '
import sys
from collections import defaultdict
by = defaultdict(list)
for ln in sys.stdin:
    p = ln.split()
    if len(p) >= 2: by[p[1]].append((int(p[0]), p[2] if len(p) > 2 else "?"))
def rng(ids):
    ids = sorted(ids); out = []; a = b = ids[0]
    for x in ids[1:]:
        if x == b + 1: b = x
        else: out.append(str(a) if a == b else "%d-%d" % (a, b)); a = b = x
    out.append(str(a) if a == b else "%d-%d" % (a, b)); return ", ".join(out)
tot = 0
for n in sorted(by):
    ids = [v for v, _ in by[n]]; tot += len(ids)
    print("  %s  (%d containers, %d running):  %s" % (n, len(ids), sum(1 for _, s in by[n] if s == "running"), rng(ids)))
print(); print("Total: %d containers tagged doomwall." % tot)
'
}

# ---- gather ----------------------------------------------------------------
mapfile -t NODE_LINES < <(list_nodes)
[ "${#NODE_LINES[@]}" -gt 0 ] || die "could not read the cluster node list (pvesh get /cluster/status)."
mapfile -t CT_LINES < <(list_cts)
declare -A N_IP N_KIND N_ON N_CTS
NODE_NAMES=()
for line in "${NODE_LINES[@]}"; do
  read -r name ip kind online <<<"$line"
  [ -n "$name" ] || continue
  NODE_NAMES+=("$name"); N_IP[$name]=$ip; N_KIND[$name]=$kind; N_ON[$name]=$online; N_CTS[$name]=""
done
for line in "${CT_LINES[@]}"; do
  [ -n "$line" ] || continue
  read -r id node _ <<<"$line"
  N_CTS[$node]="${N_CTS[$node]:-} $id"
done

echo
echo "FULL UNINSTALL of the DOOM WALL"
echo "Removes: every container tagged doomwall, the DOOM network setup created, the dashboard"
echo "service, DOOM Wall backups, and the doom-wall folders. NEVER touches vmbr0, other guests"
echo "or VMs, other SDN zones, or the Alpine container template."
echo
PROBLEMS=()
echo "1) Containers (tag: doomwall) - stopped and destroyed"
if [ "${#CT_LINES[@]}" -eq 0 ] || [ -z "${CT_LINES[0]}" ]; then
  echo "  none found"
else
  printf '%s\n' "${CT_LINES[@]}" | print_plan
  for name in "${NODE_NAMES[@]}"; do
    [ -n "${N_CTS[$name]// /}" ] || continue
    if [ "${N_ON[$name]}" != online ]; then PROBLEMS+=("node $name is OFFLINE but holds doomwall containers"); continue; fi
    if [ "${N_KIND[$name]}" = remote ] && ! node_run "$name" "${N_IP[$name]}" remote true >/dev/null 2>&1; then
      PROBLEMS+=("cannot ssh to node $name (${N_IP[$name]}) but it holds doomwall containers")
    fi
  done
fi
echo
echo "2) DOOM network"
SDN=$(sdn_json)
sdn_zone=${SDN#zone=}; sdn_zone=${sdn_zone%% *}
sdn_vnet=${SDN#*vnet=}; sdn_vnet=${sdn_vnet%% *}
sdn_sub=${SDN#*subnet=}; sdn_sub=${sdn_sub%% *}
sdn_others=${SDN#*others=}
echo "  SDN subnet $SUBNET_ID (10.77.0.0/16): $([ "$sdn_sub" = yes ] && echo present || echo 'not found')"
echo "  SDN vnet $VNET:                  $([ "$sdn_vnet" = yes ] && echo present || echo 'not found')"
echo "  SDN zone $ZONE:                   $([ "$sdn_zone" = yes ] && echo present || echo 'not found')"
for f in "$GW_FILE" "$OLD_VMBR77" "$OLD_VMBR77_OFF"; do
  echo "  file $f: $([ -e "$f" ] && echo present || echo 'not found')"
done
declare -A STALE LEFT
for name in "${NODE_NAMES[@]}"; do
  [ "${N_ON[$name]}" = online ] || continue
  kind=${N_KIND[$name]}
  if [ "$kind" = remote ] && ! node_run "$name" "${N_IP[$name]}" remote true >/dev/null 2>&1; then
    STALE[$name]="unreachable"; LEFT[$name]="unreachable"; continue
  fi
  STALE[$name]=$(node_run "$name" "${N_IP[$name]}" "$kind" "$(fill "$STALE_TPL" "$(tree_for "$kind")" "$(parent_for "$kind")" "$(sysnet_for "$kind")")" 2>/dev/null)
  LEFT[$name]=$(node_run "$name" "${N_IP[$name]}" "$kind" "$(fill "$LIST_TPL" "$(tree_for "$kind")" "$(parent_for "$kind")" "$(sysnet_for "$kind")")" 2>/dev/null)
  echo "  interface doomnet on $name: ${STALE[$name]:-absent}"
done
echo "  Left alone: vmbr0, /etc/network/interfaces entries setup did not create, other SDN zones/vnets (${sdn_others})"
echo
echo "3) Dashboard service doomwall-dashboard - stopped, disabled, unit file removed"
echo "  unit file $UNIT: $([ -e "$UNIT" ] && echo present || echo 'not found')"
echo
echo "4) DOOM Wall backups and leftover state - deleted (only doom-wall-backup-* and script-made .bak / add-more-state.json)"
echo "5) Game folders - deleted (this node last)"
for name in "${NODE_NAMES[@]}"; do
  [ "${N_ON[$name]}" = online ] || { echo "  $name: offline, cannot check"; continue; }
  txt=${LEFT[$name]}
  if [ "$txt" = unreachable ]; then echo "  $name: unreachable, cannot check"; continue; fi
  if [ -z "$txt" ]; then echo "  $name: nothing found"; continue; fi
  echo "  $name$([ "${N_KIND[$name]}" = local ] && echo ' (this node, folder removed last)'):"
  while IFS= read -r l; do
    case "$l" in B:*) echo "    backup  ${l#B:}" ;; T:*) echo "    folder  ${l#T:}" ;; S:*) echo "    state   ${l#S:}" ;; esac
  done <<<"$txt"
done
echo
echo "Left alone: the Alpine container template, other guests/VMs, other SDN zones, vmbr0."

if [ "${#PROBLEMS[@]}" -gt 0 ]; then
  echo
  for p in "${PROBLEMS[@]}"; do echo "!! $p"; done
  echo "!! Not safe to continue: fix the above and run again. Nothing was changed."
  exit 1
fi
if [ "$DRY" = 1 ]; then echo; echo "Dry run: nothing was deleted or changed."; exit 0; fi

echo
printf 'Type YES (capital letters) to uninstall all of the above: '
IFS= read -r ANSWER || ANSWER=""
if [ "$ANSWER" != "YES" ]; then echo "Cancelled. Nothing was deleted."; exit 0; fi

FAILED=0
step() {   # description, command... (shows the real error text; counts failures)
  local d=$1 out; shift
  if out=$("$@" 2>&1); then echo "  ok: $d"; else echo "  !! FAILED: $d: $out"; FAILED=$((FAILED + 1)); fi
}

# ---- 1. containers --------------------------------------------------------------
run_cts_on_nodes() {
  local pids=() name ids kind
  for name in "${NODE_NAMES[@]}"; do
    ids=$(xargs <<<"${N_CTS[$name]}")
    [ -n "$ids" ] || continue
    kind=${N_KIND[$name]}
    echo "  [$name] destroying $(wc -w <<<"$ids") containers (4 at a time)..."
    (
      if [ "$kind" = local ]; then
        # shellcheck disable=SC2086
        printf '%s\n' "$WORKER" | bash -s -- $ids 2>&1
      else
        printf '%s\n' "$WORKER" | ssh -o BatchMode=yes -o ConnectTimeout=8 -o HostKeyAlias="$name" \
          -o UserKnownHostsFile="$PVE/nodes/$name/ssh_known_hosts" root@"${N_IP[$name]}" "bash -s -- $ids" 2>&1
      fi | sed -u "s/^/  [$name] /"
    ) &
    pids+=($!)
  done
  for p in "${pids[@]}"; do wait "$p"; done
}
refresh_cts() {
  mapfile -t CT_LINES < <(list_cts)
  for name in "${NODE_NAMES[@]}"; do N_CTS[$name]=""; done
  for line in "${CT_LINES[@]}"; do [ -n "$line" ] || continue; read -r id node _ <<<"$line"; N_CTS[$node]="${N_CTS[$node]:-} $id"; done
}
BEFORE=${#CT_LINES[@]}; [ -n "${CT_LINES[0]:-}" ] || BEFORE=0
echo
echo "== 1. Containers =="
if [ "$BEFORE" -eq 0 ]; then echo "  none to destroy"; else
  run_cts_on_nodes
  refresh_cts
  if [ -n "${CT_LINES[0]:-}" ]; then
    echo "  ${#CT_LINES[@]} containers are still there after the first pass; trying those again..."
    run_cts_on_nodes
    refresh_cts
  fi
fi
if [ -n "${CT_LINES[0]:-}" ]; then
  echo
  echo "!! ABORTED: ${#CT_LINES[@]} doomwall containers are STILL PRESENT:"
  printf '%s\n' "${CT_LINES[@]}" | print_plan
  echo "!! The network, dashboard service, backups, and game files were NOT touched."
  echo "!! Look at the [node] FAIL/WARN lines above, then run this script again."
  exit 1
fi
echo "  verified: 0 doomwall containers remain on any node (destroyed $BEFORE)."
echo "Deleted $BEFORE containers."

# ---- 2. network -----------------------------------------------------------
echo
echo "== 2. DOOM network =="
SDN=$(sdn_json)
case "$SDN" in *"subnet=yes"*) step "delete subnet $SUBNET_ID" pvesh delete "/cluster/sdn/vnets/$VNET/subnets/$SUBNET_ID" ;; *) echo "  subnet already gone" ;; esac
case "$SDN" in *"vnet=yes"*) step "delete vnet $VNET" pvesh delete "/cluster/sdn/vnets/$VNET" ;; *) echo "  vnet already gone" ;; esac
if [ -e "$GW_FILE" ]; then
  step "remove $GW_FILE" rm -f "$GW_FILE"
  ifreload -a >/dev/null 2>&1 || true
else echo "  no $GW_FILE"; fi
case "$SDN" in *"zone=yes"*) step "delete zone $ZONE" pvesh delete "/cluster/sdn/zones/$ZONE" ;; *) echo "  zone already gone" ;; esac
step "apply SDN (pvesh set /cluster/sdn; vmbr0 is not changed)" pvesh set /cluster/sdn
if [ -e "$OLD_VMBR77" ]; then ifdown vmbr77 >/dev/null 2>&1 || true; step "remove old $OLD_VMBR77" rm -f "$OLD_VMBR77"; fi
[ -e "$OLD_VMBR77_OFF" ] && step "remove $OLD_VMBR77_OFF" rm -f "$OLD_VMBR77_OFF"
SDN=$(sdn_json)
case "$SDN" in
  *"vnet=no"*)
    sleep "${DOOMWALL_SETTLE:-3}"
    for name in "${NODE_NAMES[@]}"; do
      [ "${N_ON[$name]}" = online ] || continue
      kind=${N_KIND[$name]}
      cur=$(node_run "$name" "${N_IP[$name]}" "$kind" "$(fill "$STALE_TPL" "" "" "$(sysnet_for "$kind")")" 2>/dev/null)
      case "$cur" in
        "present ports=0") step "remove leftover doomnet interface on $name" node_run "$name" "${N_IP[$name]}" "$kind" "$(fill "$STALE_RM_TPL" "" "" "$(sysnet_for "$kind")")" ;;
        present*) echo "  doomnet on $name still has ports ($cur); left alone" ;;
      esac
    done ;;
esac

# ---- 3. service ----------------------------------------------------------
echo
echo "== 3. Dashboard service =="
systemctl disable --now doomwall-dashboard >/dev/null 2>&1 || true
if [ -e "$UNIT" ]; then
  step "remove $UNIT" rm -f "$UNIT"
  systemctl daemon-reload >/dev/null 2>&1 || true
else echo "  no unit file (service already gone)"; fi

# ---- 4. backups, 5. game folders ------------------------------------------------
echo
echo "== 4. DOOM Wall backups =="
for name in "${NODE_NAMES[@]}"; do
  [ "${N_ON[$name]}" = online ] || { echo "  $name: offline, skipped"; continue; }
  kind=${N_KIND[$name]}
  out=$(node_run "$name" "${N_IP[$name]}" "$kind" "$(fill "$RM_BACKUPS_TPL" "$(tree_for "$kind")" "$(parent_for "$kind")" "")" 2>&1) \
    || { echo "  !! $name: could not remove backups: $out"; FAILED=$((FAILED + 1)); continue; }
  if [ -n "$out" ]; then while IFS= read -r l; do echo "  [$name] $l"; done <<<"$out"; else echo "  [$name] no backups found"; fi
done
echo
echo "== 5. Game folders on the other nodes =="
for name in "${NODE_NAMES[@]}"; do
  [ "${N_KIND[$name]}" = remote ] || continue
  [ "${N_ON[$name]}" = online ] || { echo "  $name: offline, skipped"; continue; }
  out=$(node_run "$name" "${N_IP[$name]}" remote "$(fill "$RM_TREE_TPL" /root/doom-wall /root "")" 2>&1) || out="FAILED $out"
  echo "  [$name] $out"
  case "$out" in FAILED*) FAILED=$((FAILED + 1)) ;; esac
done

echo
echo "Summary:"
echo "  containers destroyed: $BEFORE (0 remain)"
echo "  DOOM network ($ZONE / $VNET / 10.77.0.0/16) removed; vmbr0 not touched"
echo "  dashboard service removed"
echo "  backups and game folders on the other nodes removed"
echo "  left alone: Alpine container template, other guests, other SDN zones, vmbr0"
if [ "$FAILED" -gt 0 ]; then
  echo
  echo "!! $FAILED step(s) failed (see lines marked !!). This node's game folder was NOT deleted."
  echo "!! Fix the problem and run this script again; it is safe to re-run."
  exit 1
fi

echo
echo "== 6. This node: backups and game folder (last) =="
FINISH=$(mktemp /tmp/doomwall-finish-uninstall.XXXXXX)
cat > "$FINISH" <<'FINISH_END'
#!/bin/bash
TREE=$1; PARENT=$2
for d in "$PARENT"/doom-wall-backup-*; do [ -d "$d" ] && rm -rf -- "$d" && echo "  removed $d"; done
if [ -d "$TREE" ]; then
  rm -rf -- "$TREE"
  if [ -d "$TREE" ]; then echo "  !! could not remove $TREE"; rm -f "$0"; exit 1; fi
  echo "  removed $TREE"
else echo "  $TREE already gone"; fi
echo
echo "Uninstall finished."
echo "Left alone: the Alpine container template, other guests, other SDN zones, vmbr0."
rm -f "$0"
FINISH_END
chmod +x "$FINISH"
# The script (or doomwall.sh that started it) may live inside the folder being deleted,
# so hand over to a /tmp copy instead of deleting under ourselves.
exec /bin/bash "$FINISH" "$TREE" "$PARENT"
