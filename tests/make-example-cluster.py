#!/usr/bin/env python3
"""Write example (fake) cluster answers for box tests. No real LAN IPs or hostnames.

  python3 tests/make-example-cluster.py [outdir]
Default outdir is tests/fixtures/ (gitignored). IPs are from TEST-NET-1 (192.0.2.0/24).
"""
import json, os, sys

OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures")

# Four example nodes. Numbers are round documentation values, not a real lab.
NODES = [
    # name, ip, cpus, ram_gb, disk_gb, local
    ("node1", "192.0.2.11", 8, 8, 300, True),
    ("node2", "192.0.2.12", 6, 32, 140, False),
    ("node3", "192.0.2.13", 4, 12, 50, False),
    ("node4", "192.0.2.14", 4, 4, 50, False),
]
GB = 2**30
SAFE = "dpkg -s ifupdown2 >/dev/null && echo ifupdown2; ifquery -a -c >/dev/null 2>&1 && echo match || echo differs; grep -c '^source /etc/network/interfaces.d' /etc/network/interfaces; test -e /etc/network/interfaces.new && echo PENDING || true"


def status(cpus, ram_gb, disk_gb):
    ram, disk = ram_gb * GB, disk_gb * GB
    return {
        "cpu": 0.1, "idle": 1000, "wait": 0, "uptime": 3600, "kversion": "Linux 6.8.0-example",
        "pveversion": "pve-manager/9.0/example",
        "cpuinfo": {"cores": cpus, "cpus": cpus, "sockets": 1, "mhz": "2000.000",
                    "model": "Example CPU", "vendor": "Example", "hvm": "1", "flags": "",
                    "family": "0", "user_hz": 100},
        "memory": {"total": ram, "used": int(ram * 0.2), "free": int(ram * 0.8), "available": int(ram * 0.75)},
        "swap": {"total": 0, "used": 0, "free": 0},
        "rootfs": {"total": disk, "used": int(disk * 0.1), "avail": int(disk * 0.9), "free": int(disk * 0.9)},
        "loadavg": [0.2, 0.2, 0.2],
        "boot-info": {"mode": "efi"}, "current-kernel": {"version": "6.8.0-example"}, "ksm": {"shared": 0},
    }


def storage(disk_gb):
    total = disk_gb * GB
    return [{"storage": "local-lvm", "type": "lvmthin", "content": "rootdir,images", "enabled": 1, "active": 1,
             "shared": 0, "total": total, "used": int(total * 0.1), "avail": int(total * 0.9), "used_fraction": 0.1}]


def network(ip):
    return [
        {"iface": "nic0", "type": "eth", "method": "manual", "families": ["inet"], "exists": 1, "active": 1, "priority": 3},
        {"iface": "vmbr0", "type": "bridge", "method": "static", "families": ["inet"], "exists": 1, "active": 1,
         "autostart": 1, "address": ip, "cidr": ip + "/24", "netmask": "24", "gateway": "192.0.2.1",
         "bridge_ports": "nic0", "bridge_stp": "off", "bridge_fd": "0", "priority": 5},
    ]


def ok(obj):
    return {"rc": 0, "out": json.dumps(obj) + "\n", "err": ""}


def main():
    os.makedirs(OUT, exist_ok=True)
    rec = {}
    rec["pvesh get /cluster/status --output-format json"] = ok(
        [{"type": "cluster", "id": "cluster", "name": "example", "nodes": 4, "quorate": 1, "version": 4, "cluster-id": "examplecluster"}]
        + [{"type": "node", "id": f"node/{n}", "name": n, "ip": ip, "online": 1, "local": int(local), "nodeid": i, "level": ""}
           for i, (n, ip, *_, local) in enumerate(NODES, 1)]
    )
    for name, ip, cpus, ram, disk, local in NODES:
        rec[f"pvesh get /nodes/{name}/status --output-format json"] = ok(status(cpus, ram, disk))
        rec[f"pvesh get /nodes/{name}/storage --content rootdir --enabled 1 --output-format json"] = ok(storage(disk))
        rec[f"pvesh get /nodes/{name}/network --output-format json"] = ok(network(ip))
        cmd = (["sh", "-c", SAFE] if local else
               ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "-o", f"HostKeyAlias={name}",
                "-o", f"UserKnownHostsFile=/etc/pve/nodes/{name}/ssh_known_hosts", f"root@{ip}", SAFE])
        rec[" ".join(cmd)] = {"rc": 0, "out": "ifupdown2\nmatch\n1\n", "err": ""}
    rec["pvesh get /cluster/resources --type vm --output-format json"] = ok([
        {"type": "lxc", "vmid": vid, "id": f"lxc/{vid}", "node": "node1", "name": f"doom-{vid}",
         "status": "stopped" if vid in (301, 304) else "running", "tags": "doomwall",
         "maxcpu": 1, "maxmem": 67108864, "maxdisk": 268435456, "cpu": 0, "mem": 0, "disk": 0,
         "uptime": 0, "template": 0}
        for vid in (301, 302, 303, 304, 305)
    ])
    rec["pvesh get /cluster/sdn/zones --output-format json"] = ok([])
    rec["pvesh get /cluster/sdn/vnets --output-format json"] = ok([])
    with open(os.path.join(OUT, "cluster-readonly.json"), "w") as f:
        json.dump(rec, f, indent=1)
        f.write("\n")

    resources = []
    for name, ip, cpus, ram, disk, local in NODES:
        ram_b, disk_b = ram * GB, disk * GB
        resources.append({"type": "node", "id": f"node/{name}", "node": name, "status": "online",
                          "cpu": 0.1, "maxcpu": cpus, "mem": int(ram_b * 0.2), "maxmem": ram_b,
                          "disk": int(disk_b * 0.1), "maxdisk": disk_b, "uptime": 3600})
        resources.append({"type": "storage", "id": f"storage/{name}/local-lvm", "storage": "local-lvm",
                          "node": name, "status": "available", "shared": 0, "disk": int(disk_b * 0.1),
                          "maxdisk": disk_b, "plugintype": "lvmthin"})
    with open(os.path.join(OUT, "cluster-resources.json"), "w") as f:
        json.dump(resources, f, indent=1)
        f.write("\n")
    print(f"wrote example cluster answers in {OUT} (192.0.2.x, node1-node4)")


if __name__ == "__main__":
    main()
