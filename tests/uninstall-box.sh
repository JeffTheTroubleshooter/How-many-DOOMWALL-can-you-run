#!/bin/bash
# Box-only test of proxmox/doomwall-uninstall.sh (fake pvesh/pct/ssh/systemctl). Never reaches 10.0.0.x.
# Reproduces the real bug: the first uninstall used plain "ssh" inside "while read" loops, which swallowed the
# loop's input, so only the first remote container was destroyed and 299 were left. Old code must FAIL here;
# the new script must remove every tagged container on every node.
#   tests/old-buggy/doomwall-7e50d15.sh is the exact buggy script from commit 7e50d15.
set -uo pipefail
SRC="$(cd "$(dirname "$0")/.." && pwd)"
export DWT; DWT=$(mktemp -d /tmp/dw-uninst.XXXX)
export DOOMWALL_TEST=1 DOOMWALL_NODE=node1 DWT_SSH_DRAIN_STDIN=1 DWT_STRICT_PCT=1 DWT_SSH_NOMKTREE=1 DOOMWALL_SETTLE=0
export DOOMWALL_PVE=$DWT/pve DOOMWALL_NETD=$DWT/netd DOOMWALL_SYSTEMD=$DWT/systemd DOOMWALL_TREE=$DWT/root
export DOOMWALL_SYSNET=$DWT/sysnet
export DWT_FIXTURE=$DWT/fx/cluster-readonly.json
export PATH="$SRC/tests/mock-apply/bin:$PATH"
echo "test folder: $DWT"
fail() { echo "FAIL: $*"; exit 1; }
python3 "$SRC/tests/make-example-cluster.py" "$DWT/fx" >/dev/null
STAND=$DWT/standalone/doomwall-uninstall.sh   # runs from OUTSIDE the game folder, like /root/doomwall-uninstall.sh
mkdir -p "$DWT/standalone"; cp "$SRC/proxmox/doomwall-uninstall.sh" "$STAND"

ntagged() { grep -l '^tags: doomwall' "$DWT"/pve/nodes/*/lxc/*.conf 2>/dev/null | wc -l; }
ntagged_on() { grep -l '^tags: doomwall' "$DWT"/pve/nodes/"$1"/lxc/*.conf 2>/dev/null | wc -l; }

seed() {   # fresh fake cluster state
  rm -rf "$DWT/pve" "$DWT/netd" "$DWT/systemd" "$DWT/root" "$DWT/remote" "$DWT/sysnet" "$DWT"/doom-wall-backup-* "$DWT/log" "$DWT/sdn.json" "$DWT/vmbr0-keep" "$DWT/other-backup-keep"
  mkdir -p "$DWT/netd" "$DWT/systemd" "$DWT/root/proxmox" "$DWT/sysnet/doomnet/brif" "$DWT/sysnet/vmbr0"
  for n in node1 node2 node3 node4; do mkdir -p "$DWT/pve/nodes/$n/lxc" "$DWT/pve/nodes/$n/qemu-server"; done
  echo "name: some-vm" > "$DWT/pve/nodes/node1/qemu-server/100.conf"
  printf 'hostname: other-ct\n#running\n' > "$DWT/pve/nodes/node1/lxc/999.conf"
  python3 - <<'PY'
import os
P=os.environ["DOOMWALL_PVE"]
for node, ids in {"node1": range(301,346), "node4": range(406,416), "node3": range(428,451), "node2": range(497,531)}.items():
    for v in ids:
        open(f"{P}/nodes/{node}/lxc/{v}.conf","w").write(f"tags: doomwall\nnet0: name=eth0,bridge=doomnet\nhostname: doom{v}\n#running\n")
# one locked CT on a remote node, one stopped CT
open(f"{P}/nodes/node2/lxc/500.conf","w").write("tags: doomwall\nlock: backup\nnet0: bridge=doomnet\n#running\n")
open(f"{P}/nodes/node3/lxc/430.conf","w").write("tags: doomwall;extra\nnet0: bridge=doomnet\n")
PY
  echo "iface doomnet inet static" > "$DWT/netd/doomwall-gw"
  echo "iface vmbr77 inet static" > "$DWT/netd/doomwall"
  echo "iface leftover" > "$DWT/doomwall-vmbr77.disabled"
  echo "iface vmbr0 inet static" > "$DWT/vmbr0-keep"; echo "iface unrelated" > "$DWT/netd/unrelated-iface"
  mkdir -p "$DWT/doom-wall-backup-x" "$DWT/other-backup-keep"; echo b > "$DWT/doom-wall-backup-x/f"; echo keep > "$DWT/other-backup-keep/f"
  echo keep > "$DWT/alpine-template-keep.tar.xz"
  echo "conf" > "$DWT/root/proxmox/doomwall.conf"; echo old > "$DWT/root/proxmox/doomwall.conf.bak"; echo m > "$DWT/root/marker"
  for n in node2 node3 node4; do mkdir -p "$DWT/remote/$n/doom-wall/proxmox"; echo t > "$DWT/remote/$n/doom-wall/marker"; done
  mkdir -p "$DWT/remote/node2/doom-wall-backup-old"
  cp "$SRC/dashboard/doomwall-dashboard.service" "$DWT/systemd/doomwall-dashboard.service"
  python3 -c "import json,os; T=os.environ['DWT']; json.dump({'zones':[{'zone':'dwall','type':'vxlan'},{'zone':'otherzone','type':'vlan'}],'vnets':[{'vnet':'doomnet','zone':'dwall'},{'vnet':'othervnet','zone':'otherzone'}],'subnets':{'doomnet':[{'id':'dwall-10.77.0.0-16','subnet':'10.77.0.0/16','gateway':'10.77.0.1'}]}}, open(T+'/sdn.json','w'))"
}
untouched_ok() {
  [ -f "$DWT/pve/nodes/node1/qemu-server/100.conf" ] || fail "VM 100 touched"
  [ -f "$DWT/pve/nodes/node1/lxc/999.conf" ] || fail "untagged CT 999 touched"
  [ -f "$DWT/vmbr0-keep" ] && [ -f "$DWT/netd/unrelated-iface" ] && [ -f "$DWT/alpine-template-keep.tar.xz" ] && [ -f "$DWT/other-backup-keep/f" ] || fail "something that must stay was removed"
  grep -q otherzone "$DWT/sdn.json" && grep -q othervnet "$DWT/sdn.json" || fail "other SDN zone/vnet removed"
  [ -d "$DWT/sysnet/vmbr0" ] || fail "vmbr0 touched"
}
total=112   # 45 + 10 + 23 + 34 (includes one locked and one stopped CT)

echo; echo "======= A) the mock behaves like real ssh: the loop bug is real ======="
printf '1\n2\n3\n4\n' > "$DWT/ids"; : > "$DWT/seen-bad"; : > "$DWT/seen-good"
# (this is the bug, on purpose)
# shellcheck disable=SC2095
while read -r i; do ssh -o HostKeyAlias=node2 -o UserKnownHostsFile=/dev/null root@x "echo $i >> $DWT/seen-bad"; done < "$DWT/ids"
while read -r i; do ssh -n -o HostKeyAlias=node2 -o UserKnownHostsFile=/dev/null root@x "echo $i >> $DWT/seen-good"; done < "$DWT/ids"
[ "$(wc -l < "$DWT/seen-bad")" = 1 ] || fail "mock ssh did not reproduce the stdin-swallow (got $(wc -l < "$DWT/seen-bad"))"
[ "$(wc -l < "$DWT/seen-good")" = 4 ] || fail "ssh -n should process all items"
echo "ok: plain ssh in a while-read loop handled 1 of 4 items; ssh -n handled 4 of 4"

echo; echo "======= B) OLD uninstall (7e50d15, vendored in tests/old-buggy) on the same cluster: must LEAVE containers behind (the bug) ======="
seed
tar -C "$SRC" -c proxmox dashboard container/bin container/alpine wads doomwall-setup.sh 2>/dev/null | tar -C "$DWT/root" -x
cp "$SRC/tests/old-buggy/doomwall-7e50d15.sh" "$DWT/root/proxmox/doomwall.sh"     # the exact buggy script Jeffrey ran
cp "$SRC/tests/mock-apply/doomwall.conf.live" "$DWT/root/proxmox/doomwall.conf"
(cd "$DWT/root/proxmox" && printf 'YES\n' | bash ./doomwall.sh uninstall > "$DWT/old-run.txt" 2>&1); true
left=$(ntagged); echo "old code: $left tagged containers left of $total"
[ "$left" -gt 0 ] || fail "old code was expected to leave containers behind (bug not reproduced)"
echo "ok: bug reproduced with the old code ($left left)"

echo; echo "======= C) NEW: dry-run changes nothing and shows the full plan ======="
seed; : > "$DWT/log"
"$STAND" --dry-run > "$DWT/dry.txt" 2>&1 || { cat "$DWT/dry.txt"; fail "dry-run exited non-zero"; }
cat "$DWT/dry.txt"
grep -q "Total: $total containers tagged doomwall" "$DWT/dry.txt" || fail "dry-run total wrong"
for n in node1 node2 node3 node4; do grep -q "^  $n  (" "$DWT/dry.txt" || fail "dry-run missing $n"; done
grep -q "Dry run: nothing was deleted" "$DWT/dry.txt" || fail "dry-run message"
[ "$(ntagged)" = "$total" ] || fail "dry-run deleted containers"
grep -qE "pct\[[a-z0-9]+\] (stop|destroy)|pvesh (delete|set)|rm " "$DWT/log" && fail "dry-run changed something"
[ -d "$DWT/root" ] && [ -f "$DWT/netd/doomwall-gw" ] || fail "dry-run removed files"
echo "ok"

echo; echo "======= D) NEW: anything but exact YES cancels ======="
for ans in yes Yes y NO ""; do
  printf '%s\n' "$ans" | "$STAND" > "$DWT/no.txt" 2>&1; grep -q "Cancelled" "$DWT/no.txt" || fail "answer '$ans' did not cancel"
done
"$STAND" < /dev/null > "$DWT/no.txt" 2>&1; grep -q "Cancelled" "$DWT/no.txt" || fail "EOF did not cancel"
[ "$(ntagged)" = "$total" ] || fail "cancelled run deleted containers"
echo "ok"

echo; echo "======= E) NEW: YES removes every tagged container on EVERY node, then the rest ======="
: > "$DWT/log"
printf 'YES\n' | "$STAND" > "$DWT/yes.txt" 2>&1 || { cat "$DWT/yes.txt"; fail "uninstall exited non-zero"; }
tail -32 "$DWT/yes.txt"
[ "$(ntagged)" = 0 ] || fail "$(ntagged) tagged containers remain"
for n in node1 node2 node3 node4; do [ "$(ntagged_on $n)" = 0 ] || fail "containers left on $n"; done
grep -q "verified: 0 doomwall containers remain" "$DWT/yes.txt" || fail "no verification line"
untouched_ok
grep -q '"dwall"' "$DWT/sdn.json" && fail "zone dwall still there"; grep -q doomnet "$DWT/sdn.json" && fail "vnet doomnet still there"
[ ! -e "$DWT/netd/doomwall-gw" ] && [ ! -e "$DWT/netd/doomwall" ] && [ ! -e "$DWT/doomwall-vmbr77.disabled" ] || fail "network files remain"
[ ! -e "$DWT/systemd/doomwall-dashboard.service" ] || fail "service unit remains"
[ ! -e "$DWT/root" ] && [ ! -d "$DWT/doom-wall-backup-x" ] || fail "local folder/backups remain"
for n in node2 node3 node4; do [ ! -e "$DWT/remote/$n/doom-wall" ] || fail "game folder remains on $n"; done
[ ! -e "$DWT/remote/node2/doom-wall-backup-old" ] || fail "remote backup remains"
grep -q "ok: remove leftover doomnet interface on node1" "$DWT/yes.txt" || fail "stale doomnet interface not cleaned"
grep -q "pct\[node2\] destroy 500 " "$DWT/log" && grep -q "pct\[node2\] unlock 500" "$DWT/log" || fail "locked container was not unlocked/destroyed"
grep -q "ssh\[node[234]\] n=0 .*bash -s" "$DWT/log" || fail "expected remote workers"
grep -E "^ssh\[" "$DWT/log" | grep -v "bash -s" | grep -v " n=1 " && fail "an ssh call without -n"
echo "ok: $total containers gone on all 4 nodes, locked one handled, nothing else touched"

echo; echo "======= F) NEW: re-run on an already-clean cluster is safe (idempotent) ======="
printf 'YES\n' | "$STAND" > "$DWT/again.txt" 2>&1 || { cat "$DWT/again.txt"; fail "re-run failed"; }
grep -q "none found" "$DWT/again.txt" && grep -q "Uninstall finished" "$DWT/again.txt" || { cat "$DWT/again.txt"; fail "re-run output"; }
untouched_ok; echo "ok"

echo; echo "======= G) NEW: the real situation: containers still there, but network, service, backups and local folder ALREADY gone ======="
seed
rm -rf "$DWT/root" "$DWT/doom-wall-backup-x" "$DWT/netd/doomwall-gw" "$DWT/netd/doomwall" "$DWT/doomwall-vmbr77.disabled" "$DWT/systemd/doomwall-dashboard.service" "$DWT/remote/node2/doom-wall"
python3 -c "import json,os; T=os.environ['DWT']; json.dump({'zones':[{'zone':'otherzone','type':'vlan'}],'vnets':[{'vnet':'othervnet','zone':'otherzone'}],'subnets':{}}, open(T+'/sdn.json','w'))"
mkdir -p "$DWT/sysnet/doomnet/brif"   # stale interface, as seen on every node
printf 'YES\n' | "$STAND" > "$DWT/g.txt" 2>&1 || { cat "$DWT/g.txt"; fail "standalone run failed without the game folder"; }
[ "$(ntagged)" = 0 ] || fail "containers remain"
[ ! -e "$DWT/remote/node3/doom-wall" ] && [ ! -e "$DWT/remote/node4/doom-wall" ] || fail "remote game folders remain"
grep -q "ok: remove leftover doomnet interface on node1" "$DWT/g.txt" || fail "stale doomnet not cleaned"
untouched_ok; echo "ok"

echo; echo "======= H) NEW: a container that cannot be destroyed -> ABORT before touching network/service/files ======="
seed; export DWT_PCT_STUCK="310 500"
printf 'YES\n' | "$STAND" > "$DWT/h.txt" 2>&1; rc=$?
unset DWT_PCT_STUCK
tail -12 "$DWT/h.txt"
[ "$rc" != 0 ] || fail "should exit non-zero"
grep -q "ABORTED: 2 doomwall containers are STILL PRESENT" "$DWT/h.txt" || fail "no abort message"
[ "$(ntagged)" = 2 ] || fail "expected exactly the 2 stuck containers, got $(ntagged)"
grep -q '"dwall"' "$DWT/sdn.json" && [ -f "$DWT/netd/doomwall-gw" ] && [ -f "$DWT/systemd/doomwall-dashboard.service" ] && [ -d "$DWT/root" ] && [ -d "$DWT/remote/node3/doom-wall" ] && [ -d "$DWT/doom-wall-backup-x" ] || fail "something after the container step was touched despite the abort"
grep -q "pvesh delete\|pvesh set" "$DWT/log" && fail "SDN changed despite abort"
untouched_ok; echo "ok: aborted with the 2 stuck containers listed; network/service/files untouched"

echo; echo "======= I) NEW: node unreachable but holds containers -> refuse before the YES prompt ======="
seed; export DWT_SSH_DOWN="node3"
printf 'YES\n' | "$STAND" > "$DWT/i.txt" 2>&1; rc=$?
unset DWT_SSH_DOWN
grep -q "cannot ssh to node node3" "$DWT/i.txt" && [ "$rc" != 0 ] || { cat "$DWT/i.txt"; fail "unreachable node not refused"; }
[ "$(ntagged)" = "$total" ] || fail "containers deleted despite unreachable node"
echo "ok"

echo; echo "======= J) tagged-only: a stray non-doomwall CT with tag lookalike survives ======="
seed; printf 'tags: notdoomwall\n#running\n' > "$DWT/pve/nodes/node2/lxc/700.conf"; printf 'tags: doomwall-extra\n' > "$DWT/pve/nodes/node3/lxc/701.conf"
printf 'YES\n' | "$STAND" > "$DWT/j.txt" 2>&1 || fail "run failed"
[ -f "$DWT/pve/nodes/node2/lxc/700.conf" ] && [ -f "$DWT/pve/nodes/node3/lxc/701.conf" ] || fail "lookalike CT destroyed"
untouched_ok; echo "ok"

rm -rf "$DWT"
echo; echo "PASS  doomwall-uninstall.sh: bug reproduced on old code; new script removes all tagged CTs on all nodes, aborts when any remain, idempotent, nothing else touched"
