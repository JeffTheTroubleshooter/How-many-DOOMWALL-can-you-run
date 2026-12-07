#!/usr/bin/env python3
"""Add N more DOOM WALL containers, or remove the ones this script added.

  lib/add-more.sh 50
  lib/add-more.sh --dry-run 50
  lib/add-more.sh --remove-added     # asks you to type YES; only IDs recorded in add-more-state.json
"""
import json, os, re, shlex, shutil, subprocess, sys, time, urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime

HERE = os.environ.get("HERE") or os.path.dirname(os.path.abspath(__file__))
ROOT = os.environ.get("ROOT") or os.path.dirname(HERE)
DW = os.environ.get("DW") or f"python3 {HERE}/dw.py"
STATE_PATH = os.path.join(ROOT, "config", "add-more-state.json")
CONF_PATH = os.path.join(ROOT, "config", "doomwall.conf")
PVE = os.environ.get("DOOMWALL_PVE", "/etc/pve")

# Same measured numbers the planner uses (see setup.py / VIDEO-NOTES).
RAM_ACTUAL_MB = 17
RAM_LIMIT_MB = 64
PLAN_RAM_MB = RAM_ACTUAL_MB * 1.5
CPU_CORE_SHARE = 0.045
CPU_CAP = 0.85
DISK_ALLOC_GB = 0.25
BATCH = 4  # creates in flight per node (nodes themselves run in parallel)

# --------------------------------------------------------------------------- helpers
def sh(cmd, check=True, capture=True, env=None):
    if isinstance(cmd, str):
        p = subprocess.run(cmd, shell=True, capture_output=capture, text=True, env=env)
    else:
        p = subprocess.run(cmd, capture_output=capture, text=True, env=env)
    if check and p.returncode != 0:
        raise RuntimeError((p.stderr or p.stdout or f"exit {p.returncode}").strip())
    return p

def dw(*args):
    cmd = DW.split() + list(args)
    p = sh(cmd)
    return (p.stdout or "").strip()

def pvesh(*args):
    p = sh(["pvesh", *args, "--output-format", "json"])
    return json.loads(p.stdout or "null")

def cfg(key, default=""):
    try:
        v = dw("get", key)
        return v if v != "" else default
    except Exception:
        return default

def node_ssh_cmd(node, ip, remote):
    return ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", f"HostKeyAlias={node}",
            "-o", f"UserKnownHostsFile={PVE}/nodes/{node}/ssh_known_hosts", f"root@{ip}", remote]

def local_node():
    return os.environ.get("DOOMWALL_NODE") or os.uname().nodename.split(".")[0]

def load_conf_nodes():
    raw = cfg("NODES")
    out = []
    for item in raw.split():
        name, rng = item.split(":")
        a, b = rng.split("-")
        out.append((name, int(a), int(b)))
    return out

def compress_ranges(owned):
    """owned: {node: sorted unique ids} -> 'node:a-b node:c-d ...' keeping node order."""
    parts = []
    for name in owned:
        ids = sorted(set(owned[name]))
        if not ids:
            continue
        start = prev = ids[0]
        for i in ids[1:]:
            if i == prev + 1:
                prev = i
            else:
                parts.append(f"{name}:{start}-{prev}")
                start = prev = i
        parts.append(f"{name}:{start}-{prev}")
    return " ".join(parts)

def patch_conf_nodes(new_value, dry):
    lines = open(CONF_PATH).read().splitlines()
    out, seen = [], False
    for ln in lines:
        if re.match(r"^NODES=", ln):
            out.append(f'NODES="{new_value}"')
            seen = True
        else:
            out.append(ln)
    if not seen:
        out.append(f'NODES="{new_value}"')
    text = "\n".join(out) + "\n"
    if dry:
        return
    bak = CONF_PATH + ".bak"
    if not os.path.exists(bak):
        shutil.copy2(CONF_PATH, bak)
    open(CONF_PATH, "w").write(text)

def load_state():
    try:
        return json.load(open(STATE_PATH))
    except Exception:
        return {"batches": []}

def save_state(st):
    tmp = STATE_PATH + ".tmp"
    with open(tmp, "w") as f:
        json.dump(st, f, indent=1)
        f.write("\n")
    os.replace(tmp, STATE_PATH)

# --------------------------------------------------------------------------- detect + plan
def detect():
    st = pvesh("get", "/cluster/status")
    nodes = []
    loc = local_node()
    for x in st:
        if x.get("type") != "node":
            continue
        n = {"name": x["name"], "ip": x.get("ip", ""), "online": bool(x.get("online")),
             "local": bool(x.get("local")) or x["name"] == loc}
        if n["online"]:
            s = pvesh("get", f"/nodes/{n['name']}/status")
            n["cpus"] = int(s.get("cpuinfo", {}).get("cpus") or 0)
            n["cpu"] = float(s.get("cpu") or 0)
            mem = s.get("memory") or {}
            n["mem_total"] = int(mem.get("total") or 0)
            n["mem_free"] = int(mem.get("available") or mem.get("free") or 0)
            stor = pvesh("get", f"/nodes/{n['name']}/storage", "--content", "rootdir", "--enabled", "1") or []
            stor = [t for t in stor if t.get("active")]
            stor.sort(key=lambda t: -t.get("avail", 0))
            n["disk_avail"] = int(stor[0]["avail"]) if stor else 0
            n["storage"] = stor[0]["storage"] if stor else cfg("ROOTFS_STORAGE", "local-lvm")
        nodes.append(n)
    res = pvesh("get", "/cluster/resources", "--type", "vm") or []
    ours, guests = {}, {}
    for g in res:
        if not g.get("vmid"):
            continue
        vid = int(g["vmid"])
        guests[vid] = g
        if g.get("type") == "lxc" and "doomwall" in (g.get("tags") or ""):
            ours[vid] = g
    # also trust /etc/pve for IDs the API might miss
    if os.path.isdir(f"{PVE}/nodes"):
        for nd in os.listdir(f"{PVE}/nodes"):
            for kind, typ in (("lxc", "lxc"), ("qemu-server", "qemu")):
                d = f"{PVE}/nodes/{nd}/{kind}"
                if not os.path.isdir(d):
                    continue
                for fn in os.listdir(d):
                    if not fn.endswith(".conf"):
                        continue
                    vid = int(fn[:-5])
                    guests.setdefault(vid, {"vmid": vid, "node": nd, "type": typ, "tags": ""})
                    try:
                        txt = open(os.path.join(d, fn)).read()
                    except OSError:
                        continue
                    if typ == "lxc" and re.search(r"^tags:.*\bdoomwall\b", txt, re.M):
                        ours.setdefault(vid, {"vmid": vid, "node": nd, "type": "lxc", "tags": "doomwall",
                                              "status": "running" if "#running" in txt or "status: running" in txt else "stopped"})
    return {"nodes": nodes, "ours": ours, "guests": guests}

def room_for(n, have):
    if not n.get("online") or not n.get("cpus"):
        return {"cpu": 0, "ram": 0, "disk": 0, "max": 0, "per": CPU_CORE_SHARE,
                "cpu_now": 0, "cpu_after_est": 0}
    cpus = n["cpus"]
    cpu_now = float(n.get("cpu") or 0)
    # Observed per-game core share when the node already has DOOM games and a real CPU reading;
    # otherwise the planner's 4.5%. Always cap at 85% of the node's threads.
    if have > 0 and cpu_now >= 0.05:
        per = (cpu_now * cpus) / have
        per = max(0.02, min(per, 0.12))
    else:
        per = CPU_CORE_SHARE
    cap = int(cpus * CPU_CAP / per)
    room_cpu = max(0, cap - have)
    # also don't walk past the 85% line from the *current* reading
    if cpu_now >= CPU_CAP:
        room_cpu = 0
    else:
        room_cpu = min(room_cpu, max(0, int((CPU_CAP - cpu_now) * cpus / per)))
    reserve = max(1.0 * 2**30, 0.15 * n["mem_total"])
    room_ram = max(0, int((n["mem_free"] - reserve) / (PLAN_RAM_MB * 2**20)))
    room_disk = max(0, int((n.get("disk_avail") or 0) / 2**30 * 0.8 / DISK_ALLOC_GB))
    mx = min(room_cpu, room_ram, room_disk)
    return {"cpu": room_cpu, "ram": room_ram, "disk": room_disk, "max": mx, "per": per,
            "cpu_now": cpu_now, "cap": cap}

def plan(info, want):
    have = {}
    for v, g in info["ours"].items():
        have[g["node"]] = have.get(g["node"], 0) + 1
    by_name = {n["name"]: n for n in info["nodes"]}
    rooms = {n["name"]: room_for(n, have.get(n["name"], 0)) for n in info["nodes"]}
    # Prefer nodes with RAM headroom (the big box first), only if they still have CPU room under 85%.
    order = sorted((n["name"] for n in info["nodes"] if n.get("online") and rooms[n["name"]]["max"] > 0),
                   key=lambda k: (-by_name[k]["mem_total"], -rooms[k]["max"], k))
    split, left = {k: 0 for k in rooms}, want
    for k in order:
        take = min(left, rooms[k]["max"])
        split[k] = take
        left -= take
        if left <= 0:
            break
    used = set(info["guests"]) | set(info["ours"])
    nxt = max(used) + 1 if used else 301
    # IDs: first free integers, handed out in the same prefer-order (big RAM node first).
    new = {k: [] for k in split}
    for k in order:
        for _ in range(split[k]):
            while nxt in used:
                nxt += 1
            new[k].append(nxt)
            used.add(nxt)
            nxt += 1
    return {"have": have, "rooms": rooms, "split": split, "new": new, "left": left, "order": order}

def print_plan(info, want, pl):
    by_name = {n["name"]: n for n in info["nodes"]}
    total_now = sum(pl["have"].values())
    adding = sum(len(v) for v in pl["new"].values())
    print(f"Plan: add {want} DOOM containers  (currently {total_now} on the wall)")
    print(f"  per game (measured): {RAM_ACTUAL_MB} MB RAM actual (limit {RAM_LIMIT_MB} MB), "
          f"~{CPU_CORE_SHARE*100:.1f}% of one core (uses each node's real CPU if it's higher), "
          f"cap at {int(CPU_CAP*100)}% of the node's threads.")
    print()
    tot_cpu_now = tot_cpu_after = tot_ram_now = tot_ram_after = tot_thr = tot_ram = 0
    for n in info["nodes"]:
        k = n["name"]
        r, h, ids = pl["rooms"][k], pl["have"].get(k, 0), pl["new"].get(k) or []
        cpus = n.get("cpus") or 0
        add = len(ids)
        after = h + add
        cpu_now = r["cpu_now"]
        cpu_after = cpu_now + add * r["per"] / cpus if cpus else 0
        ram_now = (n.get("mem_total") or 0) - (n.get("mem_free") or 0)
        ram_after = ram_now + add * RAM_ACTUAL_MB * 2**20
        idrng = f"{ids[0]}-{ids[-1]}" if ids else "-"
        if not n.get("online"):
            why = "offline"
        elif add:
            why = "ADD"
        elif r["max"] == 0:
            why = "FULL"
        else:
            why = "unused"
        print(f"  {k:<10} have {h:3d}  room {r['max']:3d}  (CPU {cpu_now*100:4.0f}% -> {cpu_after*100:4.0f}%, "
              f"RAM +{add*RAM_ACTUAL_MB} MB)  new IDs {idrng:<12}  {why}")
        tot_thr += cpus
        tot_ram += n.get("mem_total") or 0
        tot_cpu_now += cpu_now * cpus
        tot_cpu_after += cpu_after * cpus
        tot_ram_now += ram_now
        tot_ram_after += ram_after
    print()
    print(f"  After: {total_now + adding} DOOMs  "
          f"(cluster CPU ~{tot_cpu_after:.1f} of {tot_thr} threads, {tot_cpu_after/tot_thr*100 if tot_thr else 0:.0f}%; "
          f"RAM ~{tot_ram_after/2**30:.1f} GB used of {tot_ram/2**30:.1f} GB, "
          f"games themselves ~{(total_now+adding)*RAM_ACTUAL_MB/1024:.1f} GB actual).")
    if pl["left"]:
        print(f"  !! only {adding} fit under the {int(CPU_CAP*100)}% CPU / RAM cap; {pl['left']} would not be placed.")
    return adding

# --------------------------------------------------------------------------- create
def net0_for(vid):
    return dw("netcfg", str(vid))

def run_on(node, ip, is_local, remote):
    name = node if isinstance(node, str) else node["name"]
    if is_local:
        return sh(remote, check=False)
    cmd = node_ssh_cmd(name, ip, remote)
    return sh(cmd, check=False)

def copy_tree_to(node, ip):
    excl = "--exclude=./vendor --exclude=./container/objs --exclude=./.local-test --exclude=./screens --exclude=./package --exclude=./logs --exclude=./.git --exclude=./dashboard/round.json"
    remote = "mkdir -p /root/doom-wall && tar -C /root/doom-wall -xz"
    cmd = f"tar -C {shlex.quote(ROOT)} -cz {excl} . | " + " ".join(shlex.quote(c) for c in node_ssh_cmd(node, ip, remote))
    p = sh(cmd, check=False)
    if p.returncode != 0:
        print(f"  !! could not copy the doom-wall folder to {node}: {(p.stderr or p.stdout or '')[:200]}")
        return False
    return True

def create_one(node, ip, is_local, vid, storage, ts, binp, wad, initd, setup, memory, swap, cores, disk, port, skill, extra):
    net = net0_for(vid)
    # write a tiny conf to push; on the remote node the paths must exist (we copied the tree)
    remote_root = ROOT if is_local else "/root/doom-wall"
    conf_text = (
        f'DOOMWALL_ID="{vid}"\nDOOMWALL_PORT="{port}"\n'
        f'DOOMWALL_SKILL="{skill}"\nDOOMWALL_RESPAWN="0"\nDOOMWALL_EXTRA="{extra}"\n'
    )
    tmp = f"/tmp/doomwall-ct-{vid}.conf"
    open(tmp, "w").write(conf_text)
    # create + start + install, as one remote script so we don't SSH per step
    # The Alpine template is looked up ON the node that creates the container (right CPU type, one that exists
    # there, downloaded if missing) - the same way create-containers.sh does it.
    inst = f"""set -e
ARCH=$(dpkg --print-architecture 2>/dev/null || echo amd64)
TEMPLATE=$(pveam list {shlex.quote(ts)} 2>/dev/null | awk -v a="_${{ARCH}}." '/alpine-.*-default/ && index($1, a) {{print $1}}' | sort -V | tail -1)
if [ -z "$TEMPLATE" ]; then
  pveam update >/dev/null 2>&1 || true
  T=$(pveam available --section system 2>/dev/null | awk -v a="_${{ARCH}}." '/alpine-.*-default/ && index($2, a) {{print $2}}' | sort -V | tail -1)
  [ -n "$T" ] || {{ echo "no Alpine template for $ARCH on this node"; exit 1; }}
  pveam download {shlex.quote(ts)} "$T" >/dev/null
  TEMPLATE={shlex.quote(ts)}:vztmpl/$T
fi
pct create {vid} "$TEMPLATE" --hostname doom-{vid} --ostype alpine --unprivileged 1 \
  --cores {cores} --memory {memory} --swap {swap} \
  --rootfs {shlex.quote(str(storage))}:{disk} --net0 {shlex.quote(net)} \
  --tags doomwall --description 'DOOM WALL game container - created by add-more.sh' \
  --onboot 1 >/dev/null
pct start {vid}
for i in $(seq 1 30); do pct exec {vid} -- true 2>/dev/null && break; sleep 1; done
pct exec {vid} -- mkdir -p /opt/doomwall /usr/local/bin /etc/conf.d
pct push {vid} {shlex.quote(remote_root)}/container/bin/doomwall /usr/local/bin/doomwall --perms 0755
pct push {vid} {shlex.quote(remote_root)}/wads/{os.path.basename(wad)} /opt/doomwall/game.wad --perms 0644
pct push {vid} {shlex.quote(remote_root)}/container/alpine/doomwall.initd /etc/init.d/doomwall --perms 0755
pct push {vid} {shlex.quote(tmp if is_local else tmp)} /etc/conf.d/doomwall --perms 0644
pct push {vid} {shlex.quote(remote_root)}/container/alpine/setup-inside.sh /root/setup-inside.sh --perms 0755
pct exec {vid} -- /bin/sh /root/setup-inside.sh
"""
    # For remote, the tmp conf lives on this node. Push it over first, or embed it.
    if not is_local:
        inst = (
            f"cat > {tmp} <<'CONF'\n{conf_text}CONF\n"
            + inst.replace(f"{shlex.quote(tmp if is_local else tmp)}", tmp)
        )
    p = run_on(node, ip, is_local, inst)
    if p.returncode != 0:
        err = (p.stderr or p.stdout or "").strip()[-300:]
        return False, err
    return True, ""

def current_cpu(info, name):
    try:
        s = pvesh("get", f"/nodes/{name}/status")
        return float(s.get("cpu") or 0)
    except Exception:
        n = next((x for x in info["nodes"] if x["name"] == name), None)
        return float((n or {}).get("cpu") or 0)

def apply_creates(info, pl, dry):
    jobs = []
    for n in info["nodes"]:
        ids = pl["new"].get(n["name"]) or []
        for vid in ids:
            jobs.append((n, vid))
    if not jobs:
        return [], cfg("NODES"), {}
    lo, hi = jobs[0][1], jobs[-1][1]
    # jobs not necessarily sorted globally
    all_ids = [vid for _, vid in jobs]
    print(f"Adding DOOM {min(all_ids)} … {max(all_ids)}")
    if dry:
        return [], cfg("NODES"), {}

    # copy tree to remote nodes that will get new CTs
    loc = local_node()
    remotes = {n["name"]: n for n, _ in jobs if n["name"] != loc and not n.get("local")}
    for n in remotes.values():
        print(f"  copying the game files to {n['name']}…")
        if not copy_tree_to(n["name"], n["ip"]):
            raise SystemExit(f"cannot reach {n['name']} safely; nothing more was created")

    # update conf BEFORE creating so netcfg / ids / dashboard-list know the new ranges
    owned = {}
    for v, g in info["ours"].items():
        owned.setdefault(g["node"], []).append(int(v))
    for n, vid in jobs:
        owned.setdefault(n["name"], []).append(vid)
    # keep a stable node order: existing conf order, then any new names
    order = []
    for name, _, _ in load_conf_nodes():
        if name not in order:
            order.append(name)
    for k in owned:
        if k not in order:
            order.append(k)
    owned_ord = {k: owned[k] for k in order if k in owned}
    old_nodes = cfg("NODES")
    patch_conf_nodes(compress_ranges(owned_ord), dry=False)

    ts = cfg("TEMPLATE_STORAGE", "local")
    storage = cfg("ROOTFS_STORAGE", "local-lvm")
    binp = os.path.join(ROOT, "container", "bin", "doomwall")
    wad = os.path.join(ROOT, "wads", cfg("WAD", "freedoom1.wad"))
    if not os.path.isfile(binp):
        patch_conf_nodes(old_nodes, dry=False)
        raise SystemExit(f"missing {binp}")
    if not os.path.isfile(wad):
        patch_conf_nodes(old_nodes, dry=False)
        raise SystemExit(f"missing {wad}")
    initd = os.path.join(ROOT, "container", "alpine", "doomwall.initd")
    setup = os.path.join(ROOT, "container", "alpine", "setup-inside.sh")
    memory, swap, cores = cfg("MEMORY_MB", "64"), cfg("SWAP_MB", "0"), cfg("CORES", "1")
    disk, port, skill = cfg("DISK_GB", "0.25"), cfg("GAME_PORT", "8666"), cfg("DIFFICULTY", "4")
    extra = cfg("EXTRA_ARGS", "")

    made, stopped = [], set()
    # group by node, run nodes in parallel, BATCH at a time per node
    by_node = {}
    for n, vid in jobs:
        by_node.setdefault(n["name"], []).append((n, vid))

    import threading
    progress_lock = threading.Lock()

    def run_node(name, items):
        n0 = items[0][0]
        done_here = []
        for i in range(0, len(items), BATCH):
            if name in stopped:
                break
            chunk = items[i:i + BATCH]
            with ThreadPoolExecutor(max_workers=len(chunk)) as ex:
                futs = {ex.submit(create_one, n0["name"], n0["ip"], n0.get("local") or n0["name"] == loc,
                                  vid, storage, ts, binp, wad, initd, setup,
                                  memory, swap, cores, disk, port, skill, extra): vid
                        for n0, vid in chunk}
                for fut in as_completed(futs):
                    vid = futs[fut]
                    ok, err = fut.result()
                    if ok:
                        with progress_lock:
                            made.append(vid)
                            n_done = len(made)
                        done_here.append(vid)
                        print(f"  Adding DOOM {vid}  ({n_done}/{len(jobs)}) on {name}", flush=True)
                    else:
                        print(f"  !! DOOM {vid} on {name} failed: {err or 'pct error'}", flush=True)
            cpu = current_cpu(info, name)
            if cpu > CPU_CAP and name not in stopped:
                print(f"  !! {name} hit {cpu*100:.0f}% CPU — stopping further adds on this node", flush=True)
                stopped.add(name)
        return done_here

    with ThreadPoolExecutor(max_workers=max(1, len(by_node))) as ex:
        futs = [ex.submit(run_node, name, items) for name, items in by_node.items()]
        for fut in as_completed(futs):
            fut.result()

    made.sort()
    # NODES was widened before creating; if some (or all) creations failed, put it back to what really exists
    planned = {vid for _, vid in jobs}
    if set(made) != planned:
        real = {}
        for v, g in info["ours"].items():
            real.setdefault(g["node"], []).append(int(v))
        for n, vid in jobs:
            if vid in set(made):
                real.setdefault(n["name"], []).append(vid)
        real_ord = {k: real[k] for k in order if k in real}
        patch_conf_nodes(compress_ranges(real_ord) if real_ord else old_nodes, dry=False)
        print(f"  NODES in config/doomwall.conf set back to what exists ({len(made)} of {len(planned)} were created)")
    return made, old_nodes, owned_ord

def refresh_list():
    p = sh([os.path.join(HERE, "make-dashboard-list.sh")], check=False)
    # print last lines
    out = (p.stdout or "").strip().splitlines()
    for line in out[-4:]:
        print("  " + line)

def join_round(ids):
    if not ids:
        return
    port = cfg("DASHBOARD_PORT", "8080")
    base = os.environ.get("DOOMWALL_DASH_URL") or f"http://127.0.0.1:{port}"
    try:
        with urllib.request.urlopen(base + "/api/round", timeout=3) as r:
            rnd = json.loads(r.read().decode())
    except Exception as e:
        print(f"  (dashboard not reachable at {base}; new bots will still appear on the wall, "
              f"start a round if you want them in Endless)")
        return
    if rnd.get("state") != "running":
        print("  !! No round is running. The new bots will die and stay dead (tiles show SIGNAL LOST) until you open the")
        print("     dashboard and press START ROUND (Endless keeps every tile alive).")
        return
    q = ",".join(str(i) for i in ids)
    req = urllib.request.Request(base + "/api/round/join?ids=" + q, method="POST")
    joined = 0
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            res = json.loads(r.read().decode())
            joined = int(res.get("joined") or 0)
            print(f"  joined {joined}/{len(ids)} new bots to the {res.get('mode') or rnd.get('mode')} round")
    except Exception as e:
        print(f"  dashboard join API not available ({e}); poking games directly")
    # If the join API isn't on this dashboard yet (old process), or some pokes failed, hit the games.
    if joined < len(ids) and rnd.get("mode") == "endless":
        # need IPs from containers.json
        path = os.path.join(ROOT, "dashboard", "containers.json")
        try:
            data = json.load(open(path))
        except Exception:
            return
        by = {int(c["id"]): c for c in data.get("containers", [])}
        gport = int(cfg("GAME_PORT", "8666") or 8666)
        ok = 0
        for i in ids:
            c = by.get(i)
            if not c or not c.get("ip"):
                continue
            try:
                urllib.request.urlopen(f"http://{c['ip']}:{gport}/newround?respawn=12&pressure=0", timeout=2).read()
                ok += 1
            except Exception:
                pass
        if ok:
            print(f"  poked {ok} new games directly (Endless respawn on)")

def final_count():
    try:
        lines = dw("list").splitlines()
        run = sum(1 for ln in lines if ln.split()[-1:] == ["running"])
        return run, len(lines)
    except Exception:
        return 0, 0

# --------------------------------------------------------------------------- undo
def undo():
    st = load_state()
    ids = []
    for b in st.get("batches") or []:
        ids.extend(b.get("ids") or [])
    # unique, keep order
    seen, all_ids = set(), []
    for i in ids:
        if i not in seen:
            seen.add(i); all_ids.append(i)
    if not all_ids:
        print("No containers on file from add-more.sh (missing or empty add-more-state.json). Nothing to remove.")
        return 0
    # map id -> node via current ours / pve tree
    info = detect()
    to_del = []
    for i in all_ids:
        g = info["ours"].get(i) or info["guests"].get(i)
        if not g:
            print(f"  CT {i} is already gone")
            continue
        if "doomwall" not in (g.get("tags") or "") and i not in info["ours"]:
            print(f"  !! CT {i} is not a doomwall container — leaving it alone")
            continue
        to_del.append((i, g.get("node", "?")))
    if not to_del:
        print("Nothing left to remove.")
        # still drop the state file? leave it
        return 0
    print("These DOOM WALL containers were created by add-more.sh and would be STOPPED and DELETED:")
    print()
    for i, n in to_del:
        print(f"   CT {i} on {n}")
    print()
    print(f"Total: {len(to_del)} containers. Nothing else will be touched (the original wall stays).")
    if not os.environ.get("DOOMWALL_YES"):
        try:
            ans = input("Type YES (capital letters) to delete them: ")
        except EOFError:
            ans = ""
        if ans != "YES":
            print("Cancelled. Nothing was deleted.")
            return 1
    loc = local_node()
    by_ip = {n["name"]: n for n in info["nodes"]}
    for i, n in to_del:
        print(f"  deleting CT {i} on {n}")
        is_local = n == loc or (by_ip.get(n) or {}).get("local")
        ip = (by_ip.get(n) or {}).get("ip") or ""
        run_on(n, ip, is_local, f"pct stop {i} >/dev/null 2>&1 || true; pct destroy {i} --purge 1")
    # restore NODES from the first batch's previous value if present, else drop the removed ids
    prev = None
    for b in st.get("batches") or []:
        if b.get("nodes_before"):
            prev = b["nodes_before"]
            break
    if prev:
        patch_conf_nodes(prev, dry=False)
    else:
        owned = {}
        info2 = detect()
        for v, g in info2["ours"].items():
            if int(v) in seen:
                continue
            owned.setdefault(g["node"], []).append(int(v))
        if owned:
            patch_conf_nodes(compress_ranges(owned), dry=False)
    save_state({"batches": []})
    refresh_list()
    run, tot = final_count()
    print(f"Removed {len(to_del)} added containers. Now running {run} of {tot} DOOMs.")
    return 0

# --------------------------------------------------------------------------- main
def usage():
    print("""Usage:
  lib/add-more.sh 50                 create 50 more DOOM containers, start them, add them to the wall
  lib/add-more.sh --dry-run 50       show the plan only (which node, which IDs, estimated CPU and RAM)
  lib/add-more.sh --remove-added     delete ONLY the containers this script created (type YES)

Run as root on a Proxmox node (the dashboard node is fine). It never touches a
non-doomwall guest or vmbr0. New IDs are the first free numbers after the ones
already on the cluster. Placement uses the planner's measured per-game CPU and
an 85% CPU cap, and prefers nodes with RAM headroom (typically the big box
first, then the dashboard node). Nodes already at the cap are skipped.

On camera: start Endless first, then run  lib/add-more.sh 50
The dashboard list updates itself; open tabs pick up the new tiles without a reload.
""")

def parse_args(argv):
    dry, remove, want = False, False, None
    i = 0
    while i < len(argv):
        a = argv[i]
        if a in ("-h", "--help"):
            usage(); sys.exit(0)
        elif a in ("--dry-run", "-n"):
            dry = True
        elif a in ("--remove-added", "--undo", "--remove"):
            remove = True
        elif a in ("--count", "-c") and i + 1 < len(argv):
            want = argv[i + 1]; i += 1
        elif a.startswith("-"):
            sys.exit(f"unknown option {a} (try --help)")
        elif want is None:
            want = a
        else:
            sys.exit(f"unexpected argument {a}")
        i += 1
    return dry, remove, want

def main():
    dry, remove, want = parse_args(sys.argv[1:])
    if remove:
        if want is not None:
            sys.exit("do not pass a count with --remove-added")
        sys.exit(undo() or 0)
    if want is None or not re.fullmatch(r"[1-9][0-9]*", str(want)):
        usage(); sys.exit(1)
    want = int(want)
    info = detect()
    pl = plan(info, want)
    adding = print_plan(info, want, pl)
    if dry:
        print("\nDry run: nothing was created or changed.")
        sys.exit(0 if adding == want else 1)
    if adding != want:
        print(f"\nRefusing to start: only {adding} of {want} fit under the 85% CPU / RAM cap.")
        print("Run lib/add-more.sh --dry-run %d  to see the plan, or pick a smaller number." % want)
        sys.exit(1)
    made, old_nodes, _ = apply_creates(info, pl, dry=False)
    st = load_state()
    st.setdefault("batches", []).append({
        "ids": made,
        "by_node": {k: v for k, v in ((n, [vid for n2, vid in
                    [(nn, i) for nn, ids in pl["new"].items() for i in ids] if n2 == n])
                    for n in pl["new"]) if v},
        "when": datetime.now().astimezone().strftime("%Y-%m-%d %H:%M:%S %Z"),
        "nodes_before": old_nodes,
    })
    # simpler by_node
    st["batches"][-1]["by_node"] = {n: list(ids) for n, ids in pl["new"].items() if ids}
    # if some failed, only record what was actually made
    if set(made) != set(i for ids in pl["new"].values() for i in ids):
        st["batches"][-1]["ids"] = made
        st["batches"][-1]["by_node"] = {n: [i for i in ids if i in set(made)] for n, ids in pl["new"].items()}
    save_state(st)
    print("Refreshing the dashboard list…")
    refresh_list()
    join_round(made)
    run, tot = final_count()
    print(f"Now running {run} DOOMs" + (f"  ({tot} on the list)" if tot != run else ""))
    if len(made) != want:
        sys.exit(1)

if __name__ == "__main__":
    try:
        main()
    except RuntimeError as e:
        sys.exit(f"ERROR: {e}")
