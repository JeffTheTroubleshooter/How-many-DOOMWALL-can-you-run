#!/usr/bin/env python3
"""Helper used by the DOOM WALL Proxmox scripts. Runs on a Proxmox node (python3 is built in)."""
import ipaddress, json, os, re, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
PVE = os.environ.get("DOOMWALL_PVE", "/etc/pve")      # overridable only for box tests


def conf():
    c = {}
    path = os.path.join(ROOT, "config", "doomwall.conf")
    if not os.path.exists(path):
        path += ".example"
    with open(path) as f:
        for line in f:
            line = line.split("#", 1)[0].strip()
            m = re.match(r'^([A-Z_]+)=(.*)$', line)
            if m:
                c[m.group(1)] = m.group(2).strip().strip('"').strip("'")
    return c


def nodes(c):
    out = []
    for item in c["NODES"].split():
        name, rng = item.split(":")
        a, b = rng.split("-")
        out.append((name, int(a), int(b)))
    return out


def node_of(c, vmid):
    for n, a, b in nodes(c):
        if a <= vmid <= b:
            return n
    return None


def static_ip(c, vmid):
    first = min(a for _, a, _ in nodes(c))
    return str(ipaddress.ip_address(c["STATIC_START"]) + (vmid - first))


def pvesh(*args):
    out = subprocess.run(["pvesh", *args, "--output-format", "json"], capture_output=True, text=True)
    if out.returncode != 0:
        raise RuntimeError(out.stderr.strip())
    return json.loads(out.stdout or "null")


def is_ours(node, vmid):
    p = f"{PVE}/nodes/{node}/lxc/{vmid}.conf"
    try:
        with open(p) as f:
            for line in f:
                if line.startswith("tags:") and "doomwall" in line:
                    return True
                if line.startswith("["):
                    break
    except OSError:
        pass
    return False


def where_is(vmid):
    """Return (node, kind) if this ID exists anywhere in the cluster."""
    for d in os.listdir(f"{PVE}/nodes"):
        for kind in ("lxc", "qemu-server"):
            if os.path.exists(f"{PVE}/nodes/{d}/{kind}/{vmid}.conf"):
                return d, kind
    return None, None


def ours(c, only_node=None):
    """All DOOM WALL containers in the cluster: list of dicts (id, node, status)."""
    res = pvesh("get", "/cluster/resources", "--type", "vm")
    out = []
    for r in res:
        if r.get("type") != "lxc":
            continue
        vmid = int(r["vmid"])
        if node_of(c, vmid) is None:
            continue
        if not is_ours(r["node"], vmid):
            continue
        if only_node and only_node != "all" and r["node"] != only_node and node_of(c, vmid) != only_node:
            continue
        out.append({"id": vmid, "node": r["node"], "status": r.get("status", "?")})
    return sorted(out, key=lambda x: x["id"])


def check_wall(c):
    """Is there a wall to add to / show? Prints FATAL lines (run first-time setup) or UNIT-MISSING (fixable)."""
    bad = []
    try:
        if not nodes(c):
            bad.append("NODES in config/doomwall.conf is empty")
    except Exception:
        bad.append("NODES in config/doomwall.conf is not set up (still the example?)")
    if not bad:
        try:
            have = ours(c)
        except Exception as e:
            have, _ = [], bad.append(f"cannot read the cluster ({e})")
        if not have and not bad:
            bad.append("no DOOM WALL containers (tag doomwall) exist yet")
    bridge = c.get("BRIDGE", "vmbr0")
    if bridge == "doomnet":
        try:
            vnets = pvesh("get", "/cluster/sdn/vnets")
        except Exception:
            vnets = None
        if vnets is not None and not any(v.get("vnet") == "doomnet" for v in vnets):
            bad.append("the DOOM network (SDN vnet doomnet in zone dwall, 10.77.0.0/16) does not exist")
        if not os.path.exists(os.path.join(os.environ.get("DOOMWALL_SYSNET", "/sys/class/net"), "doomnet")):
            bad.append("the doomnet bridge does not exist on this node")
        netd = os.environ.get("DOOMWALL_NETD", "/etc/network/interfaces.d")
        if not os.path.exists(os.path.join(netd, "doomwall-gw")):
            bad.append("this node has no dashboard address on doomnet (interfaces.d/doomwall-gw): the dashboard could not reach the games")
    for b in bad:
        print("FATAL " + b)
    unit = os.path.join(os.environ.get("DOOMWALL_SYSTEMD", "/etc/systemd/system"), "doomwall-dashboard.service")
    if not os.path.exists(unit):
        print("UNIT-MISSING " + unit)
    return 1 if bad else 0


def container_ip(c, node, vmid):
    try:
        for i in pvesh("get", f"/nodes/{node}/lxc/{vmid}/interfaces") or []:
            if i.get("name") == "eth0" and i.get("inet"):
                return i["inet"].split("/")[0]
    except Exception:
        pass
    # static config?
    try:
        with open(f"{PVE}/nodes/{node}/lxc/{vmid}.conf") as f:
            m = re.search(r"^net0:.*\bip=([0-9.]+)/", f.read(), re.M)
            if m:
                return m.group(1)
    except OSError:
        pass
    return ""


def main():
    c = conf()
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "get":                          # dw.py get KEY
        print(c.get(sys.argv[2], ""))
    elif cmd == "range":                      # dw.py range NODE -> "first last"
        for n, a, b in nodes(c):
            if n == sys.argv[2]:
                print(a, b); return
        sys.exit(f"Node '{sys.argv[2]}' is not in NODES in doomwall.conf")
    elif cmd == "ids":                        # dw.py ids NODE -> every VMID this node owns (a node may have several ranges)
        ids = [str(i) for n, a, b in nodes(c) if n == sys.argv[2] for i in range(a, b + 1)]
        if not ids: sys.exit(f"Node '{sys.argv[2]}' is not in NODES in doomwall.conf")
        print(" ".join(ids))
    elif cmd == "nodes":
        print(" ".join(dict.fromkeys(n for n, _, _ in nodes(c))))
    elif cmd == "netcfg":                     # dw.py netcfg ID -> value for --net0
        vmid = int(sys.argv[2])
        s = f"name=eth0,bridge={c.get('BRIDGE', 'vmbr0')}"
        if c.get("VLAN"):
            s += f",tag={c['VLAN']}"
        if c.get("NET_MTU"):
            s += f",mtu={c['NET_MTU']}"
        if c.get("NET_MODE", "dhcp") == "static":
            s += f",ip={static_ip(c, vmid)}/{c.get('STATIC_CIDR', '24')},gw={c['STATIC_GATEWAY']}"
        else:
            s += ",ip=dhcp"
        print(s)
    elif cmd == "where":                      # dw.py where ID -> "node kind ours|other" or ""
        vmid = int(sys.argv[2])
        n, k = where_is(vmid)
        if n:
            print(n, k, "ours" if k == "lxc" and is_ours(n, vmid) else "other")
    elif cmd == "list":                       # dw.py list [NODE|all] -> "id node status" lines
        for x in ours(c, sys.argv[2] if len(sys.argv) > 2 else None):
            print(x["id"], x["node"], x["status"])
    elif cmd == "node-ip":                    # dw.py node-ip NODE
        for s in pvesh("get", "/cluster/status"):
            if s.get("type") == "node" and s.get("name") == sys.argv[2]:
                print(s.get("ip", "")); return
    elif cmd == "local-node":
        print(os.environ.get("DOOMWALL_NODE") or os.uname().nodename.split(".")[0])
    elif cmd == "check-wall":                 # dw.py check-wall -> problem lines; exit 1 if the wall is not set up
        sys.exit(check_wall(c))
    elif cmd == "dashboard-list":             # writes ../dashboard/containers.json
        port = int(c.get("GAME_PORT", 8666))
        items = []
        print(f"{'ID':>5}  {'NODE':<10} {'STATUS':<8} {'IP':<16}")
        for x in ours(c):
            if c.get("NET_MODE") == "static":
                ip = static_ip(c, x["id"])      # fast: no API call per container
            else:
                ip = container_ip(c, x["node"], x["id"]) if x["status"] == "running" else ""
            if not ip and c.get("NET_MODE") == "static":
                ip = static_ip(c, x["id"])
            print(f"{x['id']:>5}  {x['node']:<10} {x['status']:<8} {ip or '(unknown)':<16}")
            if ip:
                items.append({"id": x["id"], "ip": ip, "node": x["node"]})
        data = {"title": "DOOM WALL", "port": port,
                "nodes": [{"name": n, "first_id": a, "last_id": b} for n, a, b in nodes(c)],
                "containers": items}
        path = os.path.join(ROOT, "dashboard", "containers.json")
        with open(path + ".tmp", "w") as f:
            json.dump(data, f, indent=1)
        os.replace(path + ".tmp", path)
        print(f"\nWrote {len(items)} containers to {path}")
    else:
        sys.exit("usage: dw.py get|range|nodes|netcfg|where|list|node-ip|local-node|check-wall|dashboard-list")


if __name__ == "__main__":
    main()
