#!/bin/bash
# Box-only test of add-more.sh with fake pvesh/pct/ssh. Nothing on a real cluster is touched.
set -euo pipefail
SRC="$(cd "$(dirname "$0")/.." && pwd)"
export DWT=$(mktemp -d /tmp/dw-addmore.XXXX)
export DOOMWALL_TEST=1 DOOMWALL_NODE=node1
export DOOMWALL_PVE=$DWT/pve DOOMWALL_NETD=$DWT/netd DOOMWALL_SYSTEMD=$DWT/systemd DOOMWALL_SYSNET=$DWT/sysnet
export DWT_FIXTURE=$DWT/fx/cluster-readonly.json
export PATH="$SRC/tests/mock-apply/bin:$PATH"
export DOOMWALL_DASH_URL=http://127.0.0.1:18080
export NODE_PATH=/workspace/doom-wall-testtools/node_modules${NODE_PATH:+:$NODE_PATH}
echo "test folder: $DWT"

python3 "$SRC/tests/make-example-cluster.py" "$DWT/fx"

# Tighten node3 (already at the cap) and node4 (RAM full); give node1/node2 the 300-run style load.
python3 - <<'PY'
import json, os
T=os.environ["DWT"]
path=os.path.join(T,"fx/cluster-readonly.json")
rec=json.load(open(path))
GB=2**30
# keys from make-example-cluster
def patch(name, cpu, avail_gb, total_gb):
    key=f"pvesh get /nodes/{name}/status --output-format json"
    d=json.loads(rec[key]["out"])
    d["cpu"]=cpu
    tot=int(total_gb*GB)
    avail=int(avail_gb*GB)
    d["memory"]={"total": tot, "used": tot-avail, "free": avail, "available": avail}
    rec[key]["out"]=json.dumps(d)+"\n"
patch("node1", 0.61, 2.5, 8)
patch("node2", 0.64, 24, 32)
patch("node3", 0.86, 6, 12)
patch("node4", 0.25, 1.05, 4)
json.dump(rec, open(path,"w"), indent=1)
print("patched node status in fixture")
PY

mkdir -p "$DWT/root" "$DWT/netd" "$DWT/systemd" "$DWT/sysnet/doomnet"
for n in node1 node2 node3 node4; do mkdir -p "$DWT/pve/nodes/$n/lxc" "$DWT/pve/nodes/$n/qemu-server" "$DWT/pve/nodes/$n"; done
# a non-doomwall guest that must never be touched
echo "name: some-vm" > "$DWT/pve/nodes/node1/qemu-server/100.conf"

# the DOOM network exists (fake SDN, gateway file) and the dashboard service is installed
echo "iface doomnet inet static" > "$DWT/netd/doomwall-gw"
python3 -c "import json,os; T=os.environ['DWT']; json.dump({'zones':[{'zone':'dwall','type':'vxlan'}],'vnets':[{'vnet':'doomnet','zone':'dwall'}],'subnets':{}}, open(T+'/sdn.json','w'))"
cp "$SRC/dashboard/doomwall-dashboard.service" "$DWT/systemd/"
tar -C "$SRC" -c doomwall.sh uninstall.sh lib config dashboard container/bin container/alpine wads tests/add-more-live.js \
  | tar -C "$DWT/root" -x
# live-style conf, generic node names, the real 300 split
cp "$SRC/tests/mock-apply/doomwall.conf.live" "$DWT/root/config/doomwall.conf"
python3 - <<'PY'
from pathlib import Path
import os, re
p=Path(os.environ["DWT"])/"root/config/doomwall.conf"
s=p.read_text()
s=re.sub(r'^NODES=.*$', 'NODES="node1:301-405 node1:601-604 node4:406-427 node3:428-492 node2:497-600"', s, flags=re.M)
if "NET_MTU" not in s:
    s += '\nNET_MTU="1450"\n'
s=s.replace('BRIDGE="vmbr77"', 'BRIDGE="doomnet"')
p.write_text(s)
PY

# 300 doomwall confs (same split as the real wall)
python3 - <<'PY'
import os
PVE=os.environ["DOOMWALL_PVE"]
ranges={"node1": list(range(301,406))+list(range(601,605)),
        "node4": list(range(406,428)),
        "node3": list(range(428,493)),
        "node2": list(range(497,601))}
n=0
for node, ids in ranges.items():
    d=f"{PVE}/nodes/{node}/lxc"
    os.makedirs(d, exist_ok=True)
    for vid in ids:
        ip_off=vid-301
        # 10.77.1.1 + (vid-301)
        a,b=divmod(1+ip_off, 256)
        ip=f"10.77.{a}.{b}"
        open(f"{d}/{vid}.conf","w").write(
            f"tags: doomwall\nnet0: name=eth0,bridge=doomnet,ip={ip}/16,gw=10.77.0.1,mtu=1450\n#running\n")
        n+=1
print(f"seeded {n} fake containers")
PY

cd "$DWT/root/lib"
./make-dashboard-list.sh | tail -3

# start a local dashboard (this box, not his cluster)
python3 "$DWT/root/dashboard/server.py" --port 18080 --list "$DWT/root/dashboard/containers.json" \
  >"$DWT/dashboard.log" 2>&1 &
DASH_PID=$!
echo $DASH_PID > "$DWT/dashboard.pid"
cleanup() {
  kill "$DASH_PID" 2>/dev/null || true
  wait "$DASH_PID" 2>/dev/null || true
}
trap cleanup EXIT
for i in $(seq 1 25); do curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:18080/ | grep -q 200 && break; sleep 0.2; done
curl -s http://127.0.0.1:18080/containers.json | python3 -c "import json,sys;d=json.load(sys.stdin);print('dashboard list',len(d['containers']))"

export FLAG_FILE=/tmp/dw-addmore-go
export SHOT="$SRC/screens/34-add-more-350.png"
export URL="$DOOMWALL_DASH_URL/"
export EXPECT_START=300 EXPECT_END=350
rm -f "$FLAG_FILE" "$FLAG_FILE.ready"
mkdir -p "$SRC/screens"

# open the wall at 300, then (once the page is ready) run add-more
node "$SRC/tests/add-more-live.js" &
BR_PID=$!
for i in $(seq 1 50); do [ -f "$FLAG_FILE.ready" ] && break; sleep 0.2; done
[ -f "$FLAG_FILE.ready" ] || { echo "browser never became ready"; kill $BR_PID 2>/dev/null || true; exit 1; }

echo "======= --dry-run 50 ======="
./add-more.sh --dry-run 50 | tee "$DWT/dry-run.txt"
# conf must be unchanged after dry-run
grep -q 'NODES="node1:301-405 node1:601-604 node4:406-427 node3:428-492 node2:497-600"' "$DWT/root/config/doomwall.conf"

echo "======= add-more.sh 50 ======="
./add-more.sh 50 | tee "$DWT/apply.txt"
grep -q "Now running 350 DOOMs" "$DWT/apply.txt"

# wait for the already-open page to hit 350
# the browser script is already running and polling
if ! wait $BR_PID; then
  echo "browser check failed"; tail -20 "$DWT/dashboard.log" || true
  exit 1
fi

echo "======= status sees 350 ======="
./status.sh | tee "$DWT/scale.txt"
grep -q "350 of 350" "$DWT/scale.txt"

echo "======= non-doomwall guest untouched ======="
test -f "$DWT/pve/nodes/node1/qemu-server/100.conf"

echo "======= --remove-added (box only, fake containers) ======="
DOOMWALL_YES=1 ./add-more.sh --remove-added | tee "$DWT/undo.txt"
./status.sh | tee "$DWT/scale-after-undo.txt"
grep -q "300 of 300" "$DWT/scale-after-undo.txt"
test -f "$DWT/pve/nodes/node1/qemu-server/100.conf"
# new ids gone
test ! -f "$DWT/pve/nodes/node2/lxc/605.conf"
test -f "$DWT/pve/nodes/node1/lxc/301.conf"

echo
echo "PASS  add-more.sh 50 on the box: dry-run, apply, live 300->350 tiles, status 350, undo back to 300"
echo "screenshot: $SHOT"
echo "dry-run: $DWT/dry-run.txt"
