#!/usr/bin/env python3
"""DOOM WALL one-stop setup for a Proxmox cluster.  Run through ../doomwall-setup.sh (as root on any node).

  doomwall-setup.sh                    interactive: detect, ask, calculate, confirm (type YES), apply
  doomwall-setup.sh --dry-run          detect + calculate + show the plan; changes NOTHING
  doomwall-setup.sh --dry-run --count 300 --difficulty 5
  doomwall-setup.sh --uninstall        remove ONLY doomwall containers + the doomwall network (type YES)

Testing helpers: --record FILE (save every read-only answer), --mock FILE (replay them; changes are only printed).
"""
import argparse, concurrent.futures, ipaddress, json, math, os, shlex, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)

# ---- measured per-game numbers (see VIDEO-NOTES.md) ----
RAM_ACTUAL_MB = 17      # measured: Proxmox cgroup memory of one running DOOM container
RAM_LIMIT_MB = 64       # the limit each container gets
CPU_CORE_SHARE = 0.045  # measured on a four-node cluster at 300: 3.5-6% of one core per game depending on the CPU
                        # (2.5% on the faster build PC). The rounds below also watch real CPU and stop a node at 85%.
DISK_ALLOC_GB = 0.25    # 256 MB thin disk per container (about 39 MB really used, measured)
DISK_USED_GB = 0.039
PLAN_RAM_MB = RAM_ACTUAL_MB * 1.5   # planning number with 50% safety margin
CPU_BUDGET = 0.70       # use at most 70% of each node's CPU threads
CPU_TIGHT = 0.90
FIRST_ID = 301
ZONE, VNET, VXLAN_TAG = "dwall", "doomnet", 7777
SUBNET, GW = "10.77.0.0/16", "10.77.0.1"
IP_START = "10.77.1.1"
NETD = os.environ.get("DOOMWALL_NETD", "/etc/network/interfaces.d")   # overridable only for box tests
GW_FILE = f"{NETD}/doomwall-gw"


class Runner:
    def __init__(s, dry, mock=None, record=None, mock_apply=False):
        s.dry, s.mock, s.record = dry, None, record
        s.rec = {}
        if mock:   # replay recorded read-only answers; changes are only printed unless --mock-apply (box tests with fake pvesh/pct)
            s.mock = json.load(open(mock)); s.dry = dry or not mock_apply
    def read(s, cmd):
        key = " ".join(cmd)
        if s.mock is not None:
            if key not in s.mock: raise RuntimeError(f"no mock for: {key}")
            out = s.mock[key]
        else:
            p = subprocess.run(cmd, capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL)
            out = {"rc": p.returncode, "out": p.stdout, "err": p.stderr}
        s.rec[key] = out
        if out["rc"] != 0: raise RuntimeError(out["err"].strip() or f"failed: {key}")
        return out["out"]
    def try_read(s, cmd):
        try: return s.read(cmd)
        except Exception as e: return None
    def j(s, *args):
        return json.loads(s.read(["pvesh", "get", *args, "--output-format", "json"]) or "null")
    def change(s, cmd, why=""):
        shown = cmd if isinstance(cmd, str) else " ".join(shlex.quote(c) for c in cmd)
        if s.dry:
            print(f"   [would run] {shown}" + (f"   # {why}" if why else ""), flush=True); return True
        print(f"   [run] {shown}", flush=True)
        p = subprocess.run(cmd, shell=isinstance(cmd, str))
        if p.returncode != 0: print(f"   !! failed ({p.returncode}): {shown}"); return False
        return True
    def save(s):
        if s.record:
            json.dump(s.rec, open(s.record, "w"), indent=1); print(f"(recorded {len(s.rec)} answers to {s.record})")


def ssh_cmd(node, ip, remote):
    # Proxmox's own per-node host keys: no known_hosts changes needed, keys are still verified.
    return ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "-o", f"HostKeyAlias={node}",
            "-o", f"UserKnownHostsFile=/etc/pve/nodes/{node}/ssh_known_hosts", f"root@{ip}", remote]


def gb(x): return x / 2**30


# ---------------------------------------------------------------- detection
def detect(R):
    print("== 1. Detecting the cluster (read-only) ==")
    st = R.j("/cluster/status")
    cl = next((x for x in st if x.get("type") == "cluster"), {})
    nodes = []
    local = os.uname().nodename.split(".")[0] if R.mock is None else next((x["name"] for x in st if x.get("local")), "")
    for x in st:
        if x.get("type") != "node": continue
        n = {"name": x["name"], "ip": x.get("ip", ""), "online": bool(x.get("online")), "local": bool(x.get("local")) or x["name"] == local}
        if n["online"]:
            s = R.j(f"/nodes/{n['name']}/status")
            n["cpus"] = int(s.get("cpuinfo", {}).get("cpus", 0)); n["cpu_model"] = s.get("cpuinfo", {}).get("model", "")
            n["mem_total"] = s["memory"]["total"]; n["mem_free"] = s["memory"].get("available", s["memory"]["free"])
            n["load"] = float((s.get("loadavg") or [0])[0])
            stor = R.j(f"/nodes/{n['name']}/storage", "--content", "rootdir", "--enabled", "1")
            stor = [t for t in stor if t.get("active")]
            stor.sort(key=lambda t: -t.get("avail", 0))
            n["storage"] = [{"name": t["storage"], "type": t.get("type"), "avail": t.get("avail", 0)} for t in stor]
            net = R.j(f"/nodes/{n['name']}/network")
            n["bridges"] = sorted(i["iface"] for i in net if i.get("type") in ("bridge", "OVSBridge"))
            n["pending_net"] = any(i.get("changes") for i in net if isinstance(i, dict)) or False
        nodes.append(n)
    nodes.sort(key=lambda n: n["name"])
    res = R.j("/cluster/resources", "--type", "vm")
    guests = {int(g["vmid"]): g for g in res}
    zones = R.j("/cluster/sdn/zones") or []
    vnets = R.j("/cluster/sdn/vnets") or []
    print(f"   cluster '{cl.get('name','?')}', quorate={bool(cl.get('quorate'))}, nodes {sum(n['online'] for n in nodes)}/{len(nodes)} online")
    print(f"   {'NODE':<9}{'IP':<14}{'ON':<4}{'CPU':>4}  {'RAM total':>9} {'RAM free':>9}  {'best storage (free)':<26} bridges")
    for n in nodes:
        if not n["online"]: print(f"   {n['name']:<9}{n['ip']:<14}no"); continue
        s0 = n["storage"][0] if n["storage"] else {"name": "-", "avail": 0}
        print(f"   {n['name']:<9}{n['ip']:<14}yes {n['cpus']:>4}  {gb(n['mem_total']):>7.1f}GB {gb(n['mem_free']):>7.1f}GB  {s0['name']+' (%.0f GB)' % gb(s0['avail']):<26} {','.join(n['bridges'])}")
    ours = {v: g for v, g in guests.items() if "doomwall" in (g.get("tags") or "")}
    others = sorted(v for v in guests if v not in ours)
    print(f"   existing guests: {len(guests)} (DOOM WALL: {len(ours)} {sorted(ours) if ours else ''}; others, never touched: {others})")
    print(f"   SDN zones: {[z['zone'] for z in zones] or 'none'}   vnets: {[v['vnet'] for v in vnets] or 'none'}")
    return {"cluster": cl, "nodes": nodes, "guests": guests, "ours": ours, "zones": zones, "vnets": vnets}


def check_ssh(R, info):
    print("== 2. Checking every node can be reached safely ==")
    ok = True
    for n in info["nodes"]:
        if not n["online"]: print(f"   {n['name']}: OFFLINE - cannot be used"); ok = False; continue
        if n["local"]:
            r = R.try_read(["sh", "-c", "dpkg -s ifupdown2 >/dev/null && echo ifupdown2; ifquery -a -c >/dev/null 2>&1 && echo match || echo differs; grep -c '^source /etc/network/interfaces.d' /etc/network/interfaces; test -e /etc/network/interfaces.new && echo PENDING || true"])
        else:
            r = R.try_read(ssh_cmd(n["name"], n["ip"], "dpkg -s ifupdown2 >/dev/null && echo ifupdown2; ifquery -a -c >/dev/null 2>&1 && echo match || echo differs; grep -c '^source /etc/network/interfaces.d' /etc/network/interfaces; test -e /etc/network/interfaces.new && echo PENDING || true"))
        if r is None:
            print(f"   {n['name']}: SSH FAILED (Proxmox's own host key check). Fix: run 'pvecm updatecerts' on {n['name']} and on this node, then retry.")
            n["safe"] = False; ok = False; continue
        f = r.split()
        n["safe"] = "ifupdown2" in f and "match" in f and "1" in f and "PENDING" not in f
        why = [] if n["safe"] else [w for w, bad in (("ifupdown2 missing", "ifupdown2" not in f), ("running network differs from its config file (a reload would apply hidden changes)", "match" not in f),
                                                         ("interfaces.d not included", "1" not in f), ("unapplied network changes pending", "PENDING" in f)) if bad]
        print(f"   {n['name']}: reachable; network reload safe: {'yes' if n['safe'] else 'NO - ' + '; '.join(why)}")
        ok &= n["safe"]
    return ok


# ---------------------------------------------------------------- calculation
def capacity(n, reserve_frac=0.15):
    if not n["online"]: return {"ram": 0, "cpu": 0, "disk": 0, "max": 0, "tight": 0}
    reserve = max(1.0 * 2**30, reserve_frac * n["mem_total"])
    ram_cap = max(0, int((n["mem_free"] - reserve) / (PLAN_RAM_MB * 2**20)))
    cpu_cap = int(n["cpus"] * CPU_BUDGET / CPU_CORE_SHARE)
    cpu_tight = int(n["cpus"] * CPU_TIGHT / CPU_CORE_SHARE)
    disk = n["storage"][0]["avail"] if n["storage"] else 0
    disk_cap = int(gb(disk) * 0.8 / DISK_ALLOC_GB)
    return {"ram": ram_cap, "cpu": cpu_cap, "disk": disk_cap, "max": min(ram_cap, cpu_cap, disk_cap),
            "tight": min(ram_cap, cpu_tight, disk_cap)}


def plan_split(info, count):
    nodes = [n for n in info["nodes"] if n["online"]]
    caps = {n["name"]: capacity(n) for n in nodes}
    have = {}
    for v, g in info["ours"].items(): have[g["node"]] = have.get(g["node"], 0) + 1
    total_max = sum(c["max"] for c in caps.values())
    # proportional to each node's safe capacity, never above it (overflow goes to "tight" room)
    split = {k: 0 for k in caps}
    if total_max > 0:
        for k, c in caps.items(): split[k] = int(count * c["max"] / total_max)
        left = count - sum(split.values())
        for k in sorted(caps, key=lambda k: -(caps[k]["max"] - split[k])):
            if left <= 0: break
            split[k] += 1; left -= 1
    over = {k: max(0, split[k] - caps[k]["max"]) for k in caps}
    # keep existing doomwall containers where they are (never shrink below what exists)
    for k in caps: split[k] = max(split[k], have.get(k, 0))
    return caps, split, have


def assign_ids(info, split):
    """Contiguous VMID ranges per node starting at 301; existing doomwall IDs stay on their node."""
    used_other = {v for v in info["guests"] if v not in info["ours"]}
    order = sorted(split, key=lambda k: (0 if any(g["node"] == k for g in info["ours"].values()) else 1, k))
    ranges, nxt = {}, FIRST_ID
    for k in order:
        n = split[k]
        if n == 0: continue
        mine = sorted(v for v, g in info["ours"].items() if g["node"] == k)
        start = min(mine) if mine and min(mine) >= nxt else nxt
        end = start + n - 1
        clash = [v for v in range(start, end + 1) if v in used_other or (v in info["ours"] and info["ours"][v]["node"] != k)]
        if clash: raise SystemExit(f"VMIDs {clash[:5]} are already used by something else - pick another FIRST_ID")
        ranges[k] = (start, end); nxt = end + 1
    return ranges


def show_plan(info, count, caps, split, have, ranges, difficulty):
    print(f"\n== 3. Resources for {count} containers ==")
    print(f"   per game (measured): {RAM_ACTUAL_MB} MB RAM actual (limit {RAM_LIMIT_MB} MB), ~{CPU_CORE_SHARE*100:.1f}% of one CPU core, "
          f"{int(DISK_ALLOC_GB*1024)} MB disk allocated (~{int(DISK_USED_GB*1024)} MB used)")
    print(f"   planning rules: RAM {PLAN_RAM_MB:.0f} MB each (+50% margin), keep 1 GB or 15% RAM free per node, CPU <= {int(CPU_BUDGET*100)}% of threads, disk <= 80% free")
    print(f"   NOTE: CPU per game differs per CPU (measured 3.5-6% of a core on this cluster); the build watches real CPU too\n")
    print(f"   {'NODE':<9}{'safe max':>9}{'(RAM/CPU/disk limit)':>24}{'planned':>9}{'have':>6}  {'VMIDs':<12} {'RAM need':>9} {'CPU need':>9}  verdict")
    tot = {"ram": 0, "cpu": 0, "disk": 0}
    worst = "FITS"
    for n in info["nodes"]:
        k = n["name"]
        if k not in caps: print(f"   {k:<9} offline"); continue
        c, s = caps[k], split.get(k, 0)
        ram = s * RAM_ACTUAL_MB / 1024; cpu = s * CPU_CORE_SHARE; disk = s * DISK_ALLOC_GB
        tot["ram"] += ram; tot["cpu"] += cpu; tot["disk"] += disk
        v = "FITS" if s <= c["max"] else ("TIGHT" if s <= c["tight"] else "DOES NOT FIT")
        if v != "FITS" and s == 0: v = "FITS"
        if v == "DOES NOT FIT" or (v == "TIGHT" and worst == "FITS"): worst = v
        r = f"{ranges[k][0]}-{ranges[k][1]}" if k in ranges else "-"
        lim = f"{c['ram']}/{c['cpu']}/{c['disk']}"
        print(f"   {k:<9}{c['max']:>9}{lim:>24}{s:>9}{have.get(k,0):>6}  {r:<12} {ram:>7.2f}GB {cpu:>6.2f}cor  {v}"
              f"   (CPU {cpu/n['cpus']*100:.0f}% of {n['cpus']} thr, RAM {ram/gb(n['mem_total'])*100:.0f}% of {gb(n['mem_total']):.1f}GB)")
    total_max = sum(c["max"] for c in caps.values())
    total_cpus = sum(n.get("cpus", 0) for n in info["nodes"] if n["online"])
    total_ram = sum(gb(n.get("mem_total", 0)) for n in info["nodes"] if n["online"])
    rank = ["FITS", "TIGHT", "DOES NOT FIT"]
    if count > total_max:
        tv = "DOES NOT FIT" if count > sum(c["tight"] for c in caps.values()) else "TIGHT"
        worst = max(worst, tv, key=rank.index)
    print(f"   {'TOTAL':<9}{total_max:>9}{'':>24}{sum(split.values()):>9}{sum(have.values()):>6}  {'':<12} {tot['ram']:>7.2f}GB {tot['cpu']:>6.2f}cor")
    print(f"\n   Whole cluster: {total_cpus} CPU threads, {total_ram:.1f} GB RAM. {count} games need ~{tot['ram']:.1f} GB RAM actual "
          f"(worst case at the {RAM_LIMIT_MB} MB limit: {count*RAM_LIMIT_MB/1024:.1f} GB), ~{tot['cpu']:.1f} CPU cores (ESTIMATE), "
          f"{tot['disk']:.0f} GB disk allocated (~{count*DISK_USED_GB:.0f} GB really used), {count} IP addresses from {SUBNET}.")
    print(f"   Largest safe number right now: about {total_max} containers.")
    print(f"   VERDICT: {worst}")
    print(f"   Game: difficulty {difficulty} (Last Bot Standing: start a round from the dashboard)")
    return worst


# ---------------------------------------------------------------- apply
def write_conf(R, ranges, difficulty, storage_by_node):
    p = os.path.join(HERE, "doomwall.conf")
    lines = open(p).read().splitlines()
    want = {"NODES": " ".join(f"{k}:{a}-{b}" for k, (a, b) in ranges.items()), "BRIDGE": VNET, "NET_MODE": "static",
            "STATIC_START": IP_START, "STATIC_CIDR": "16", "STATIC_GATEWAY": GW, "DIFFICULTY": str(difficulty),
            "RESPAWN_AFTER": "0", "DISK_GB": str(DISK_ALLOC_GB), "MEMORY_MB": str(RAM_LIMIT_MB), "NET_MTU": "1450"}
    stor = set(storage_by_node.values())
    if len(stor) == 1: want["ROOTFS_STORAGE"] = stor.pop()
    out, seen = [], set()
    for ln in lines:
        k = ln.split("=", 1)[0].strip()
        if k in want and not ln.lstrip().startswith("#"):
            out.append(f'{k}="{want[k]}"'); seen.add(k)
        else: out.append(ln)
    out += [f'{k}="{v}"' for k, v in want.items() if k not in seen]
    print(f"   doomwall.conf -> " + ", ".join(f"{k}={v}" for k, v in want.items()))
    if not R.dry:
        open(p + ".bak", "w").write("\n".join(lines) + "\n"); open(p, "w").write("\n".join(out) + "\n")


def setup_network(R, info, dash_node):
    print("== 5. Private network across all nodes (Proxmox SDN, VXLAN) ==")
    zones = {z["zone"]: z for z in info["zones"]}; vnets = {v["vnet"]: v for v in info["vnets"]}
    peers = ",".join(n["ip"] for n in info["nodes"] if n["online"])
    if ZONE not in zones:
        R.change(["pvesh", "create", "/cluster/sdn/zones", "--zone", ZONE, "--type", "vxlan", "--peers", peers, "--mtu", "1450"], "VXLAN tunnel between all nodes over the normal LAN")
    else:
        R.change(["pvesh", "set", f"/cluster/sdn/zones/{ZONE}", "--peers", peers], "keep peer list current")
    if VNET not in vnets:
        R.change(["pvesh", "create", "/cluster/sdn/vnets", "--vnet", VNET, "--zone", ZONE, "--tag", str(VXLAN_TAG)], "the shared virtual switch")
        R.change(["pvesh", "create", f"/cluster/sdn/vnets/{VNET}/subnets", "--subnet", SUBNET, "--type", "subnet", "--gateway", GW], "address range (documentation/IPAM)")
    if not R.change(["pvesh", "set", "/cluster/sdn"], "APPLY: Proxmox writes the SDN config and reloads networking on every node (vmbr0 itself is not changed)"):
        raise SystemExit("SDN apply failed - stopping here. Nothing else was changed.")
    R.change(f"for i in $(seq 1 30); do ip link show {VNET} >/dev/null 2>&1 && break; sleep 2; done; ip -br link show {VNET}", "wait until the switch exists here")
    if not check_reachable(R, info):
        raise SystemExit("!! A node stopped answering on the normal network after the SDN apply. STOPPING before any container change.\n"
                         "   Recover: on that node's console run 'ifreload -a'; if still broken remove the doomwall SDN with\n"
                         f"   'pvesh delete /cluster/sdn/vnets/{VNET}/subnets/{ZONE}-10.77.0.0-16; pvesh delete /cluster/sdn/vnets/{VNET}; pvesh delete /cluster/sdn/zones/{ZONE}; pvesh set /cluster/sdn'")
    # move the existing DOOM WALL containers from the old single-node bridge onto the shared switch
    for v, g in sorted(info["ours"].items()):
        R.change(f"cd {HERE} && pct_net=$(python3 dw.py netcfg {v}) && pvesh set /nodes/{g['node']}/lxc/{v}/config --net0 \"$pct_net\"",
                 f"CT {v}: onto {VNET} (Proxmox applies this live if it is running)")
    # retire the old vmbr77 (same 10.77.0.1 address) BEFORE giving the dashboard node its address on doomnet
    R.change(f"if [ -e {NETD}/doomwall ]; then ifdown vmbr77; mv {NETD}/doomwall {NETD}/../doomwall-vmbr77.disabled; fi",
             "old single-node test bridge (only DOOM WALL containers used it)")
    stanza = f"# DOOM WALL: dashboard address on the private SDN switch. Remove with doomwall-setup.sh --uninstall\niface {VNET} inet static\n\taddress {GW}/16\n"
    R.change(f"printf {shlex.quote(stanza)} > {GW_FILE}", f"on {dash_node} only; ifupdown2 merges it into the SDN bridge")
    R.change(f"ifreload -a; ip -br a show {VNET} | grep -q '{GW}/' || ip addr add {GW}/16 dev {VNET}; ip -br a show {VNET}",
             f"apply on {dash_node} only (config was checked to match the running network in step 2)")
    for v, g in sorted(info["ours"].items()):
        if g.get("status") != "running":
            R.change(["pvesh", "create", f"/nodes/{g['node']}/lxc/{v}/status/start"], f"CT {v} was stopped - the wall needs it")
    if not check_reachable(R, info):
        raise SystemExit("!! A node stopped answering after the dashboard-node network step. STOPPING before creating containers.")


def check_reachable(R, info):
    """Every node must still answer on its normal LAN address: SSH and the web UI (8006)."""
    if R.dry or R.mock is not None:
        print("   [check] every node still reachable on its LAN address (SSH + 8006)" + ("  (skipped: test mode)" if R.mock is not None else "")); return True
    ok = True
    for n in info["nodes"]:
        if not n["online"]: continue
        s = subprocess.run(["true"] if n["local"] else ssh_cmd(n["name"], n["ip"], "true"), capture_output=True, timeout=20, stdin=subprocess.DEVNULL).returncode == 0
        w = subprocess.run(["curl", "-sk", "-o", "/dev/null", "-m", "8", "-w", "%{http_code}", f"https://{n['ip']}:8006/"], capture_output=True, text=True, timeout=20).stdout.strip()
        good = s and w.isdigit() and w != "000"
        print(f"   [check] {n['name']} {n['ip']}: ssh {'ok' if s else 'FAIL'}, web 8006 {w or 'FAIL'} -> {'OK' if good else 'NOT REACHABLE'}")
        ok &= good
    return ok


BATCH = 20   # containers per node per round


def node_mem(R, n):
    st = R.j(f"/nodes/{n['name']}/status")
    m = st["memory"]; sw = st.get("swap", {})
    return m.get("available", m["free"]), m["total"], sw.get("used", 0), float(st.get("cpu", 0))


def oom_count(R, n):
    cmd = "dmesg 2>/dev/null | grep -ci 'out of memory' || true"
    r = R.try_read(["sh", "-c", cmd] if n["local"] else ssh_cmd(n["name"], n["ip"], cmd))
    try: return int((r or "0").split()[0])
    except ValueError: return 0


def create_and_update(R, info, ranges, dash_node, split):
    print("== 6. Containers (in rounds, watching each node's RAM / swap / out-of-memory) ==")
    online = [n for n in info["nodes"] if n["online"] and split.get(n["name"], 0) > 0]
    have = {k: sum(1 for g in info["ours"].values() if g["node"] == k) for k in split}
    for n in online:   # copy this folder (with the new doomwall.conf) to the other nodes
        if not n["local"]:
            R.change(f"tar -C {ROOT} -cz --exclude=./vendor --exclude=./container/objs --exclude=./.local-test --exclude=./screens --exclude=./package --exclude=./logs . | "
                     + " ".join(ssh_cmd(n["name"], n["ip"], "'mkdir -p /root/doom-wall && tar -C /root/doom-wall -xz'")), f"copy to {n['name']}")
    if R.dry:
        for n in online:
            print(f"   [would run] {n['name']}: create-containers.sh in rounds of {BATCH} up to {split[n['name']]} (stops adding to a node that gets tight)")
    else:
        os.makedirs(os.path.join(ROOT, "logs"), exist_ok=True)
        base = {}
        for n in online:
            _, _, sw, _ = node_mem(R, n); base[n["name"]] = (sw, oom_count(R, n))
        done = {n["name"]: have.get(n["name"], 0) for n in online}
        stopped = {}
        rnd = 0
        while True:
            work = [n for n in online if n["name"] not in stopped and done[n["name"]] < split[n["name"]]]
            if not work: break
            rnd += 1
            def run(n):
                k = min(split[n["name"]], done[n["name"]] + BATCH)
                cmd = f"{HERE}/create-containers.sh {k}" if n["local"] else " ".join(ssh_cmd(n["name"], n["ip"], f"/root/doom-wall/proxmox/create-containers.sh {k}"))
                with open(os.path.join(ROOT, "logs", f"create-{n['name']}.log"), "a") as lf:
                    rc = subprocess.run(cmd, shell=True, stdout=lf, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL).returncode
                return n["name"], k, rc
            with concurrent.futures.ThreadPoolExecutor(len(work)) as ex:
                for name, k, rc in ex.map(run, work):
                    done[name] = k
                    if rc != 0: print(f"   !! {name}: create-containers.sh exited {rc} (see logs/create-{name}.log)")
            line = []
            for n in online:
                av, tot, sw, cpu = node_mem(R, n); oom = oom_count(R, n)
                if n["name"] not in stopped and done[n["name"]] < split[n["name"]] and cpu > 0.80:
                    time.sleep(5); cpu = min(cpu, node_mem(R, n)[3])          # look twice: creating containers is a spike too
                reserve = max(1.0 * 2**30, 0.15 * tot)
                why = ("RAM low" if av < reserve else "swap growing" if sw - base[n["name"]][0] > 256 * 2**20
                       else "out-of-memory kills" if oom > base[n["name"]][1] else f"CPU {cpu*100:.0f}%" if cpu > 0.85 else "")
                if why and n["name"] not in stopped and done[n["name"]] < split[n["name"]]:
                    stopped[n["name"]] = why
                line.append(f"{n['name']} {done[n['name']]}/{split[n['name']]} CPU {cpu*100:.0f}% free {gb(av):.1f}G swap {sw/2**20:.0f}M" + (f" STOPPED ({why})" if n["name"] in stopped else ""))
            print(f"   round {rnd}: " + " | ".join(line), flush=True)
        for k, why in stopped.items():
            print(f"   !! stopped adding to {k} at {done[k]} containers: {why}")
    for n in info["nodes"]:
        ids = " ".join(str(v) for v, g in sorted(info["ours"].items()) if g["node"] == n["name"])
        if not (n["online"] and ids): continue
        cmd = f"{HERE}/update-containers.sh {ids}" if n["local"] else " ".join(ssh_cmd(n["name"], n["ip"], f"/root/doom-wall/proxmox/update-containers.sh {ids}"))
        R.change(cmd, f"push the current difficulty into the DOOM containers that already existed on {n['name']}")


def dashboard(R):
    print("== 7. Dashboard ==")
    R.change(f"{HERE}/make-dashboard-list.sh | tail -1", "find every container's IP")
    unit = os.environ.get("DOOMWALL_SYSTEMD", "/etc/systemd/system") + "/doomwall-dashboard.service"
    if not os.path.exists(unit):
        R.change(f"cp {ROOT}/dashboard/doomwall-dashboard.service {unit} && systemctl daemon-reload && systemctl enable doomwall-dashboard", "start on boot")
    R.change("systemctl restart doomwall-dashboard", "")


def uninstall(R, info):
    print("== UNINSTALL: only DOOM WALL containers and the DOOM WALL network ==")
    for v, g in sorted(info["ours"].items()): print(f"   CT {v} on {g['node']} ({g.get('status')})")
    print(f"   SDN zone '{ZONE}' / vnet '{VNET}' (if present), {GW_FILE}, /etc/network/interfaces.d/doomwall (vmbr77)")
    others = sorted(v for v in info["guests"] if v not in info["ours"])
    print(f"   NOT touched: {others or 'no other guests'}")
    if not R.dry and input("Type YES to remove all of the above: ").strip() != "YES":
        print("Cancelled. Nothing changed."); return
    for v, g in sorted(info["ours"].items()):
        if g.get("status") == "running": R.change(["pvesh", "create", f"/nodes/{g['node']}/lxc/{v}/status/stop"])
    for v, g in sorted(info["ours"].items()):
        R.change(["pvesh", "delete", f"/nodes/{g['node']}/lxc/{v}", "--purge", "1"])
    if any(v["vnet"] == VNET for v in info["vnets"]):
        R.change(["pvesh", "delete", f"/cluster/sdn/vnets/{VNET}/subnets/{SUBNET.replace('/', '-').replace('10.77.0.0', ZONE + '-10.77.0.0')}"], "subnet id is <zone>-<net>-<mask>")
        R.change(["pvesh", "delete", f"/cluster/sdn/vnets/{VNET}"])
    R.change(f"if [ -e {GW_FILE} ]; then rm -f {GW_FILE} && ifreload -a; fi", "remove the dashboard address on doomnet (this node only)")
    if any(z["zone"] == ZONE for z in info["zones"]):
        R.change(["pvesh", "delete", f"/cluster/sdn/zones/{ZONE}"])
        R.change(["pvesh", "set", "/cluster/sdn"], "apply: removes the doomwall switch from every node")
    R.change(f"test -e {NETD}/doomwall && (ifdown vmbr77; rm -f {NETD}/doomwall) || true", "old single-node bridge")
    R.change("systemctl disable --now doomwall-dashboard || true")


def ask(prompt, default, conv=str, ok=lambda v: True):
    while True:
        a = input(f"{prompt} [{default}]: ").strip() or str(default)
        try:
            v = conv(a)
            if ok(v): return v
        except Exception: pass
        print("   please try again")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true"); ap.add_argument("--count", type=int)
    ap.add_argument("--difficulty", type=int); ap.add_argument("--respawn", type=int, help=argparse.SUPPRESS)  # ignored; rounds never respawn
    ap.add_argument("--uninstall", action="store_true"); ap.add_argument("--yes-i-typed-it", action="store_true", help=argparse.SUPPRESS)
    ap.add_argument("--mock"); ap.add_argument("--record"); ap.add_argument("--mock-apply", action="store_true")
    a = ap.parse_args()
    R = Runner(a.dry_run, a.mock, a.record, a.mock_apply)
    if R.mock is None and os.geteuid() != 0: sys.exit("Run as root on a Proxmox node.")
    print("DOOM WALL setup" + ("   *** DRY RUN: nothing will be changed ***" if R.dry else ""))
    info = detect(R)
    if a.uninstall:
        uninstall(R, info); R.save(); return
    net_ok = check_ssh(R, info)
    interactive = sys.stdin.isatty() and a.count is None
    caps0 = {n["name"]: capacity(n) for n in info["nodes"] if n["online"]}
    maxc = sum(c["max"] for c in caps0.values())
    count = a.count if a.count is not None else ask(f"\nHow many DOOM containers in total? (safe max right now ~{maxc})", min(100, maxc), int, lambda v: 1 <= v <= 5000)
    difficulty = a.difficulty if a.difficulty is not None else (ask("Difficulty 1-5 (4 = Ultra-Violence, 5 = Nightmare)", 4, int, lambda v: 1 <= v <= 5) if interactive else 4)
    caps, split, have = plan_split(info, count)
    ranges = assign_ids(info, split)
    verdict = show_plan(info, count, caps, split, have, ranges, difficulty)
    storage = {n["name"]: n["storage"][0]["name"] for n in info["nodes"] if n["online"] and n["storage"]}
    dash = next((n["name"] for n in info["nodes"] if n["local"]), "?")
    print("\n== 4. What will change ==")
    print(f"   * network: SDN VXLAN zone '{ZONE}', vnet '{VNET}', {SUBNET}; dashboard address {GW} on {dash}. vmbr0 is NOT changed.")
    print(f"   * containers: {sum(split.values()) - sum(have.values())} new; {sum(have.values())} existing DOOM WALL containers kept and moved to {VNET}")
    print(f"   * dashboard on {dash}:8080, service doomwall-dashboard")
    if not net_ok:
        print("\n   !! The network step is NOT safe on every node (see step 2). Fix that first; nothing will be changed.")
        if not R.dry: R.save(); sys.exit(1)
    if verdict == "DOES NOT FIT":
        print(f"\n   !! {count} does not fit. Pick a smaller number (safe max ~{maxc})."); 
        if not R.dry: R.save(); sys.exit(1)
    if not R.dry:
        if input("\nType YES to make these changes: ").strip() != "YES":
            print("Cancelled. Nothing changed."); return
    else:
        print("\n   (dry run) these are the commands it would run:")
    print("== 4b. Settings ==")
    write_conf(R, ranges, difficulty, storage)
    setup_network(R, info, dash)
    create_and_update(R, info, ranges, dash, split)
    dashboard(R)
    print("\nDone." if not R.dry else "\nDry run finished - nothing was changed.")
    R.save()


if __name__ == "__main__":
    main()
