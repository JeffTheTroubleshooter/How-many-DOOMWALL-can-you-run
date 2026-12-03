#!/bin/bash
# Run exactly N DOOM WALL games, spread across the nodes in the same proportions
# as the containers already on the wall. Only tagged doomwall containers are
# started or stopped. Nothing is created or deleted.
#
#   ./scale.sh 1|10|50|100|200|300     make exactly that many run (for the filmed climb)
#   ./scale.sh                         show how many are running now
#   ./scale.sh --status                same
#
# If you ask for more than exist, it prints advice and changes nothing.
# Run as root on a Proxmox node (the dashboard node is fine).
source "$(dirname "$0")/common.sh"; need_root_pve
N=${1:-}
if [ -z "$N" ] || [ "$N" = "--status" ] || [ "$N" = "-s" ]; then
  python3 - "$DW" <<'PY'
import subprocess, sys
from collections import defaultdict
dw = sys.argv[1].split()
out = subprocess.check_output(dw + ["list"], text=True)
rows = [line.split() for line in out.splitlines() if line.strip()]
per = defaultdict(lambda: [0, 0])
run = 0
for i, n, st in rows:
    per[n][1] += 1
    if st == "running":
        per[n][0] += 1; run += 1
print(f"{run} of {len(rows)} DOOM WALL containers running")
for n in sorted(per):
    print(f"  {n}: {per[n][0]} / {per[n][1]}")
PY
  exit 0
fi
if [ "$N" = "--help" ] || [ "$N" = "-h" ]; then sed -n '2,12p' "$0"; exit 0; fi
[[ "$N" =~ ^[0-9]+$ ]] && [ "$N" -gt 0 ] || die "usage: ./scale.sh N   (a positive number, e.g. 10 or 300)"

PLAN=$(python3 - "$DW" "$N" <<'PY'
import json, subprocess, sys
from collections import defaultdict
dw, want = sys.argv[1].split(), int(sys.argv[2])
rows = [line.split() for line in subprocess.check_output(dw + ["list"], text=True).splitlines() if line.strip()]
if not rows:
    sys.exit("no DOOM WALL containers found")
by = defaultdict(list)
for i, n, st in rows:
    by[n].append((int(i), st))
for n in by:
    by[n].sort()
total = sum(len(v) for v in by.values())
running = sum(1 for v in by.values() for _, st in v if st == "running")
if want > total:
    print(json.dumps({"ok": False, "have": total, "running": running, "want": want,
                      "nodes": {n: len(v) for n, v in by.items()}}))
    sys.exit(0)
# largest-remainder share of N, proportional to how many doomwall CTs each node already has
names = sorted(by)
raw = [want * len(by[n]) / total for n in names]
tgt = [int(x) for x in raw]
rem = want - sum(tgt)
order = sorted(range(len(names)), key=lambda i: (raw[i] - tgt[i]), reverse=True)
for i in order:
    if rem <= 0: break
    if tgt[i] < len(by[names[i]]):
        tgt[i] += 1; rem -= 1
start, stop, plan = [], [], {}
for n, t in zip(names, tgt):
    cts = by[n]
    t = min(t, len(cts))
    keep = {cts[i][0] for i in range(t)}
    plan[n] = {"want": t, "have": len(cts), "now": sum(1 for _, st in cts if st == "running")}
    for vid, st in cts:
        if vid in keep and st != "running":
            start.append({"id": vid, "node": n})
        elif vid not in keep and st == "running":
            stop.append({"id": vid, "node": n})
print(json.dumps({"ok": True, "want": want, "have": total, "running": running,
                  "start": start, "stop": stop, "plan": plan}))
PY
) || die "could not plan the scale"

python3 - "$PLAN" <<'PY'
import json,sys
d=json.loads(sys.argv[1])
if not d.get("ok"):
    print("There are only %d DOOM WALL containers today ( %d running ). ./scale.sh %d would need %d more." % (d["have"], d["running"], d["want"], d["want"]-d["have"]))
    print("This helper will not create or delete anything.")
    print("For a filmed break past 300: later, run  ./doomwall-setup.sh --dry-run --count N")
    print("and only then create extra containers the scripts tag doomwall, on nodes with RAM/CPU")
    print("left (the 300-run plan had a safe max around 484). Never touch vmbr0 or non-doomwall guests.")
    sys.exit(2)
print("plan: run %d of %d (now %d running)" % (d["want"], d["have"], d["running"]))
for n,p in sorted(d["plan"].items()):
    print("  %s: %d running (now %d of %d)" % (n, p["want"], p["now"], p["have"]))
print("will start %d, stop %d" % (len(d["start"]), len(d["stop"])))
PY
ST=$?
if [ "$ST" = 2 ]; then exit 1; fi
[ "$ST" = 0 ] || die "could not print the plan"

# apply starts/stops with pvesh (works for any node from here). cap parallelism.
python3 - "$PLAN" <<'PY'
import json, subprocess, sys
from concurrent.futures import ThreadPoolExecutor, as_completed
d = json.loads(sys.argv[1])
jobs = [("stop", x) for x in d["stop"]] + [("start", x) for x in d["start"]]
if not jobs:
    print("already at %d running — nothing to do" % d["want"])
    sys.exit(0)

def one(action, x):
    r = subprocess.run(["pvesh", "create", f"/nodes/{x['node']}/lxc/{x['id']}/status/{action}"],
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    return action, x, r.returncode, (r.stderr or "").strip()

ok = fail = 0
with ThreadPoolExecutor(max_workers=16) as pool:
    futs = [pool.submit(one, a, x) for a, x in jobs]
    for fut in as_completed(futs):
        action, x, rc, err = fut.result()
        if rc == 0:
            ok += 1
            print(f"  {action} CT {x['id']} on {x['node']}")
        else:
            fail += 1
            print(f"  !! {action} CT {x['id']} on {x['node']} failed: {err[:120]}")
print(f"done: {ok} ok, {fail} failed")
sys.exit(1 if fail else 0)
PY
echo "Refreshing the dashboard list..."
"$HERE/make-dashboard-list.sh" | tail -3
echo "Wall will take a few seconds to catch up (new games need a moment to boot)."
