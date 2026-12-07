#!/bin/bash
# Box test of the APPLY path of lib/setup.py with fake pvesh/pct/ssh (nothing real is touched).
# Uses generated example cluster answers (192.0.2.x, node1-node4) — not a recording of a real lab.
set -e
SRC="$(cd "$(dirname "$0")/../.." && pwd)"; COUNT=${1:-300}
export DWT=$(mktemp -d /tmp/dw-mockapply.XXXX) DOOMWALL_TEST=1 DOOMWALL_NODE=node1
python3 "$SRC/tests/make-example-cluster.py" "$DWT/fx"
export DOOMWALL_PVE=$DWT/pve DOOMWALL_NETD=$DWT/netd DOOMWALL_SYSTEMD=$DWT/systemd DWT_FIXTURE=$DWT/fx/cluster-readonly.json
export PATH="$SRC/tests/mock-apply/bin:$PATH"
mkdir -p $DWT/root $DWT/netd $DWT/systemd; for n in node1 node2 node3 node4; do mkdir -p $DWT/pve/nodes/$n/lxc; done
tar -C "$SRC" -c doomwall.sh uninstall.sh lib config dashboard container/bin container/alpine wads | tar -C $DWT/root -x
cp "$SRC/tests/mock-apply/doomwall.conf.live" $DWT/root/config/doomwall.conf
for id in 301 302 303 304 305; do
  st=$([ $id = 301 ] || [ $id = 304 ] && echo "" || echo "#running")
  printf 'tags: doomwall\nnet0: name=eth0,bridge=vmbr77,ip=10.77.1.%d/16,gw=10.77.0.1\n%s\n' $((id-300)) "$st" > $DWT/pve/nodes/node1/lxc/$id.conf
done
echo "iface vmbr77 inet static" > $DWT/netd/doomwall
echo YES | python3 $DWT/root/lib/setup.py --mock "$DWT_FIXTURE" --mock-apply --count $COUNT --difficulty 5 --respawn 0 > $DWT/output.txt 2>&1 || { cat $DWT/output.txt; exit 1; }
echo "test folder: $DWT"
