#!/bin/bash
# Shows how many DOOM WALL containers are running, per node. Read-only.
source "$(dirname "$0")/common.sh"; need_root_pve
python3 - "$DW" <<'PYEND'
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
PYEND
