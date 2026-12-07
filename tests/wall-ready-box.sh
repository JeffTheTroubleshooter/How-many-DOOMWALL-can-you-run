#!/bin/bash
# Box-only test for "I added containers and there was no signal" (fake pvesh/pct/ssh/systemctl/pveam/SDN).
# Covers: right-CPU Alpine template per node (arm64 listed last), NODES put back when creates fail,
# Add more / Restart dashboard refuse with a clear message when the network or containers are missing,
# a missing dashboard service is installed, status says when no round is running.
set -euo pipefail
SRC="$(cd "$(dirname "$0")/.." && pwd)"
export DWT=$(mktemp -d /tmp/dw-ready.XXXX)
export DOOMWALL_TEST=1 DOOMWALL_NODE=node1 DOOMWALL_SETTLE=0
export DOOMWALL_PVE=$DWT/pve DOOMWALL_NETD=$DWT/netd DOOMWALL_SYSTEMD=$DWT/systemd DOOMWALL_SYSNET=$DWT/sysnet
export DWT_FIXTURE=$DWT/fx/cluster-readonly.json
export PATH="$SRC/tests/mock-apply/bin:$PATH"
export DOOMWALL_DASH_URL=http://127.0.0.1:18082
echo "test folder: $DWT"
fail() { echo "FAIL: $*"; exit 1; }

python3 "$SRC/tests/make-example-cluster.py" "$DWT/fx"
mkdir -p "$DWT/root" "$DWT/netd" "$DWT/systemd" "$DWT/sysnet/doomnet"
for n in node1 node2 node3 node4; do mkdir -p "$DWT/pve/nodes/$n/lxc" "$DWT/pve/nodes/$n/qemu-server"; done
echo "name: some-vm" > "$DWT/pve/nodes/node1/qemu-server/100.conf"
echo "iface doomnet inet static" > "$DWT/netd/doomwall-gw"
cp "$SRC/dashboard/doomwall-dashboard.service" "$DWT/systemd/"
SDN='{"zones":[{"zone":"dwall","type":"vxlan"}],"vnets":[{"vnet":"doomnet","zone":"dwall"}],"subnets":{}}'
echo "$SDN" > "$DWT/sdn.json"
tar -C "$SRC" -c doomwall.sh uninstall.sh lib config dashboard container/bin container/alpine wads | tar -C "$DWT/root" -x
cp "$SRC/tests/mock-apply/doomwall.conf.live" "$DWT/root/config/doomwall.conf"
ORIG='NODES="node3:301-301 node1:302-303 node2:304-305"'
python3 - <<'PY'
from pathlib import Path
import os, re
p=Path(os.environ["DWT"])/"root/config/doomwall.conf"
s=p.read_text()
s=re.sub(r'^NODES=.*$', 'NODES="node3:301-301 node1:302-303 node2:304-305"', s, flags=re.M)
s=s.replace('BRIDGE="vmbr77"', 'BRIDGE="doomnet"')
s=re.sub(r'^DASHBOARD_PORT=.*$', 'DASHBOARD_PORT="18082"', s, flags=re.M)
if "NET_MTU" not in s: s += '\nNET_MTU="1450"\n'
p.write_text(s)
import json
rec=json.load(open(os.environ["DWT_FIXTURE"]))
GB=2**30
for name in ("node1","node2","node3","node4"):
    key=f"pvesh get /nodes/{name}/status --output-format json"
    d=json.loads(rec[key]["out"]); d["cpu"]=0.2
    d["memory"]={"total": 16*GB, "used": 2*GB, "free": 14*GB, "available": 14*GB}
    rec[key]["out"]=json.dumps(d)+"\n"
json.dump(rec, open(os.environ["DWT_FIXTURE"],"w"))
for node, ids in {"node3":[301],"node1":[302,303],"node2":[304,305]}.items():
    for vid in ids:
        open(f"{os.environ['DOOMWALL_PVE']}/nodes/{node}/lxc/{vid}.conf","w").write(
            f"tags: doomwall\nnet0: name=eth0,bridge=doomnet,ip=10.77.1.{vid-300}/16,gw=10.77.0.1,mtu=1450\n#running\n")
PY
cd "$DWT/root"
lib/make-dashboard-list.sh >/dev/null
python3 dashboard/server.py --port 18082 --list dashboard/containers.json >"$DWT/dashboard.log" 2>&1 &
DASH_PID=$!
trap 'kill $DASH_PID 2>/dev/null || true; wait $DASH_PID 2>/dev/null || true' EXIT
for i in $(seq 1 25); do curl -s -o /dev/null http://127.0.0.1:18082/ && break; sleep 0.2; done
nodes_line() { grep '^NODES=' "$DWT/root/config/doomwall.conf"; }
ct_count() { find "$DWT/pve/nodes" -path '*/lxc/*.conf' | wc -l; }

echo "======= healthy wall: check-wall is clean ======="
python3 lib/dw.py check-wall | tee "$DWT/cw.txt"; [ ! -s "$DWT/cw.txt" ] || fail "healthy wall reported a problem"

echo "======= status says when NO round is running ======="
./doomwall.sh status | tee "$DWT/status.txt"
grep -q "NO round is running" "$DWT/status.txt" || fail "status does not warn that no round is running"
grep -q "START ROUND" "$DWT/status.txt"

echo "======= add more picks the template for the node's own CPU type (arm64 listed last) ======="
export DWT_PVEAM_ARM64=1 DWT_STRICT_TEMPLATE=1
[ "$(ct_count)" = 5 ]
: > "$DWT/log"
lib/add-more.sh 2 | tee "$DWT/add-arm.txt"
[ "$(ct_count)" = 7 ] || fail "expected 7 containers after add, got $(ct_count)"
grep -q "No round is running" "$DWT/add-arm.txt" || fail "add more did not say that no round is running"
grep -q "SIGNAL LOST" "$DWT/add-arm.txt"
nodes_line | tee "$DWT/n1.txt"
grep -q '306' "$DWT/n1.txt" || grep -q '30[6-9]' "$DWT/n1.txt" || fail "new ids are not in NODES"

echo "======= template missing on a node: it is downloaded there ======="
export DWT_PVEAM_EMPTY=1; rm -f "$DWT/pveam-downloaded"
lib/add-more.sh 1 | tee "$DWT/add-dl.txt"
grep -q "pveam download" "$DWT/log" || fail "template was not downloaded"
[ "$(ct_count)" = 8 ] || fail "expected 8 containers, got $(ct_count)"
unset DWT_PVEAM_EMPTY

echo "======= creates fail: NODES goes back to what exists, nothing half-registered ======="
before=$(nodes_line); n0=$(ct_count)
export DWT_PCT_FAIL_CREATE=1
if lib/add-more.sh 3 >"$DWT/add-fail.txt" 2>&1; then fail "add more reported success although every create failed"; fi
cat "$DWT/add-fail.txt"
[ "$(nodes_line)" = "$before" ] || fail "NODES left wrong after failed creates: $(nodes_line) (was $before)"
[ "$(ct_count)" = "$n0" ]
grep -q "set back to what exists" "$DWT/add-fail.txt"
unset DWT_PCT_FAIL_CREATE DWT_PVEAM_ARM64 DWT_STRICT_TEMPLATE

echo "======= dashboard service missing: installed by Add more / Restart dashboard ======="
rm -f "$DWT/systemd/doomwall-dashboard.service"; : > "$DWT/log"
./doomwall.sh restart-dashboard | tee "$DWT/restart-unit.txt"
test -f "$DWT/systemd/doomwall-dashboard.service" || fail "service file was not installed"
grep -q "installed" "$DWT/restart-unit.txt"
grep -q "systemctl enable doomwall-dashboard" "$DWT/log"; grep -q "systemctl daemon-reload" "$DWT/log"
grep -q "systemctl restart doomwall-dashboard" "$DWT/log"

refuses() {  # refuses LABEL: add + restart both refuse, change nothing
  local label=$1 n0 conf0; n0=$(ct_count); conf0=$(nodes_line); : > "$DWT/log"
  for cmd in "./doomwall.sh add 2" "./doomwall.sh restart-dashboard" "lib/add-more.sh 2"; do
    if $cmd >"$DWT/refuse.txt" 2>&1; then cat "$DWT/refuse.txt"; fail "$label: '$cmd' did not refuse"; fi
    grep -q "First-time setup" "$DWT/refuse.txt" || { cat "$DWT/refuse.txt"; fail "$label: '$cmd' gave no clear message"; }
  done
  [ "$(ct_count)" = "$n0" ] && [ "$(nodes_line)" = "$conf0" ] || fail "$label: something was changed"
  grep -q "systemctl restart" "$DWT/log" && fail "$label: dashboard was restarted anyway" || true
  echo "ok: $label -> refused, nothing changed"
}
echo "======= DOOM network missing -> refuse with a clear message ======="
echo '{"zones":[],"vnets":[],"subnets":{}}' > "$DWT/sdn.json"; refuses "no doomnet vnet"; echo "$SDN" > "$DWT/sdn.json"
mv "$DWT/sysnet/doomnet" "$DWT/doomnet-away"; refuses "no doomnet bridge on node"; mv "$DWT/doomnet-away" "$DWT/sysnet/doomnet"
mv "$DWT/netd/doomwall-gw" "$DWT/gw-away"; refuses "no gateway file"; mv "$DWT/gw-away" "$DWT/netd/doomwall-gw"
echo "======= no containers -> refuse ======="
mkdir -p "$DWT/away"; for f in $(find "$DWT/pve/nodes" -path '*/lxc/*.conf'); do mv "$f" "$DWT/away/$(echo "$f" | tr / _)"; done
refuses "no containers"
for f in "$DWT"/away/*; do b=$(basename "$f"); orig=$(echo "$b" | tr _ /); mv "$f" "$orig"; done
[ "$(ct_count)" = 8 ]
echo "======= healthy again: works ======="
python3 lib/dw.py check-wall | tee "$DWT/cw2.txt"; [ ! -s "$DWT/cw2.txt" ]
test -f "$DWT/pve/nodes/node1/qemu-server/100.conf"
echo
echo "PASS  wall-ready: right-CPU template, NODES rollback, refuse when network/containers missing, service auto-install, round hint"
