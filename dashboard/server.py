#!/usr/bin/env python3
"""DOOM WALL dashboard server (Python 3 standard library only - nothing to install).

  python3 server.py                 # uses containers.json next to this file, port 8080
  python3 server.py --port 8080 --list containers.json
  python3 server.py --scan 192.168.1.101-192.168.1.200   # also find containers by scanning

Serves the web page and relays each container's video/keyboard WebSocket
(/ws/<container id>) so the browser only ever talks to this one server.
"""
import resource
import argparse, asyncio, base64, random, hashlib, ipaddress, json, mimetypes, os, re, struct, sys, time
from urllib.parse import parse_qs

HERE = os.path.dirname(os.path.abspath(__file__))
WEB = os.path.join(HERE, "web")
STATE = {"list_path": None, "list": {}, "mtime": 0, "scanned": {}, "default_port": 8666}


def load_list():
    p = STATE["list_path"]
    try:
        m = os.path.getmtime(p)
    except OSError:
        if not STATE["list"]:
            STATE["list"] = {"title": "DOOM WALL", "port": 8666, "nodes": [], "containers": []}
        return STATE["list"]
    if m != STATE["mtime"]:
        try:
            with open(p) as f:
                STATE["list"] = json.load(f)
            STATE["mtime"] = m
            STATE["default_port"] = int(STATE["list"].get("port", 8666))
            print(f"[dashboard] loaded {len(STATE['list'].get('containers', []))} containers from {p}")
        except Exception as e:  # keep the old list if the file is half-written
            print(f"[dashboard] could not read {p}: {e}")
    return STATE["list"]


def node_for_id(lst, cid):
    for n in lst.get("nodes", []):
        if int(n.get("first_id", -1)) <= cid <= int(n.get("last_id", -1)):
            return n.get("name", "")
    return ""


def merged_list():
    lst = dict(load_list())
    conts = {int(c["id"]): dict(c) for c in lst.get("containers", [])}
    for cid, c in STATE["scanned"].items():
        if cid not in conts:
            c = dict(c)
            c["node"] = c.get("node") or node_for_id(lst, cid)
            conts[cid] = c
    lst["containers"] = [conts[k] for k in sorted(conts)]
    return lst


def find_container(cid):
    for c in merged_list()["containers"]:
        if int(c["id"]) == cid:
            return c["ip"], int(c.get("port", STATE["default_port"]))
    return None


async def send_simple(writer, status, ctype, body):
    if isinstance(body, str):
        body = body.encode()
    writer.write((f"HTTP/1.1 {status}\r\nContent-Type: {ctype}\r\nContent-Length: {len(body)}\r\n"
                  "Cache-Control: no-store\r\nConnection: close\r\n\r\n").encode() + body)
    try:
        await writer.drain()
    finally:
        writer.close()


async def pipe(r, w):
    try:
        while True:
            data = await r.read(65536)
            if not data:
                break
            w.write(data)
            await w.drain()
    except Exception:
        pass
    finally:
        try:
            w.close()
        except Exception:
            pass


async def handle(reader, writer):
    try:
        head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 15)
    except Exception:
        writer.close()
        return
    first = head.split(b"\r\n", 1)[0].decode("latin1")
    parts = first.split(" ")
    if len(parts) < 2:
        writer.close()
        return
    path = parts[1].split("?", 1)[0]
    query = parts[1].split("?", 1)[1] if "?" in parts[1] else ""

    if path == "/favicon.ico":
        writer.write(b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); await writer.drain(); writer.close(); return

    if path == "/mux":
        return await mux(reader, writer, head, query)

    m = re.fullmatch(r"/ws/(\d+)", path)
    if m:
        target = find_container(int(m.group(1)))
        if not target:
            return await send_simple(writer, "404 Not Found", "text/plain", "unknown container")
        try:
            ur, uw = await asyncio.wait_for(asyncio.open_connection(*target), 3)
        except Exception:
            return await send_simple(writer, "502 Bad Gateway", "text/plain", "container offline")
        new_head = head.replace(parts[1].encode(), b"/ws", 1)
        uw.write(new_head)
        await uw.drain()
        await asyncio.gather(pipe(reader, uw), pipe(ur, writer))
        return

    if path == "/api/newround":     # alias of START ROUND (default Last Bot Standing; ?mode=endless)
        q = dict(kv.split("=", 1) for kv in query.split("&") if "=" in kv)
        res = await round_start(q)
        return await send_simple(writer, "200 OK" if res.get("ok") else "400 Bad Request", "application/json", json.dumps(res))

    if path == "/api/round/start":  # ?mode=lbs|endless&pa=180&sa=420
        q = dict(kv.split("=", 1) for kv in query.split("&") if "=" in kv)
        res = await round_start(q)
        return await send_simple(writer, "200 OK" if res.get("ok") else "400 Bad Request", "application/json", json.dumps(res))

    if path == "/api/round":
        return await send_simple(writer, "200 OK", "application/json", json.dumps(round_public()))

    if path == "/api/round/join":   # ?ids=605,606 — add those bots to the current Endless (or LBS) round
        q = dict(kv.split("=", 1) for kv in query.split("&") if "=" in kv)
        res = await round_join(q)
        return await send_simple(writer, "200 OK" if res.get("ok") else "400 Bad Request", "application/json", json.dumps(res))

    if path == "/api/summary":
        SUMMARY["asked"] = time.time()
        if SUMMARY["task"] is None: SUMMARY["task"] = asyncio.ensure_future(summary_loop())
        return await send_simple(writer, "200 OK", "application/json", json.dumps({"t": SUMMARY["t"], "c": SUMMARY["data"]}))

    if path == "/api/cluster":
        return await send_simple(writer, "200 OK", "application/json", json.dumps(await cluster_info()))

    if path == "/containers.json":
        return await send_simple(writer, "200 OK", "application/json", json.dumps(merged_list()))

    if path == "/":
        path = "/index.html"
    fp = os.path.normpath(os.path.join(WEB, path.lstrip("/")))
    if not fp.startswith(WEB) or not os.path.isfile(fp):
        return await send_simple(writer, "404 Not Found", "text/plain", "not found")
    with open(fp, "rb") as f:
        body = f.read()
    ctype = mimetypes.guess_type(fp)[0] or "application/octet-stream"
    await send_simple(writer, "200 OK", ctype, body)


# ---------- live cluster resources (Proxmox API through pvesh, read-only) ----------
CLUSTER = {"t": 0, "data": None, "lock": None, "prev_net": None, "src": None}


async def cluster_raw():
    if CLUSTER["src"]:                       # --cluster-json FILE: replay a saved answer (testing off-cluster)
        with open(CLUSTER["src"]) as f:
            return json.load(f)
    p = await asyncio.create_subprocess_exec("pvesh", "get", "/cluster/resources", "--output-format", "json",
                                             stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
    out, _ = await asyncio.wait_for(p.communicate(), 10)
    return json.loads(out or b"[]")


def cluster_summary(res, now):
    nodes = [r for r in res if r.get("type") == "node"]
    guests = [r for r in res if r.get("type") in ("lxc", "qemu")]
    seen_shared, disk_used, disk_total = set(), 0, 0
    for s in res:
        if s.get("type") != "storage" or s.get("status") != "available" or not s.get("maxdisk"):
            continue
        if s.get("shared"):
            if s["storage"] in seen_shared: continue
            seen_shared.add(s["storage"])
        disk_used += s.get("disk", 0); disk_total += s["maxdisk"]
    on = [n for n in nodes if n.get("status") == "online"]
    cpus = sum(n.get("maxcpu", 0) for n in on)
    cpu_used = sum(n.get("cpu", 0) * n.get("maxcpu", 0) for n in on)
    net = sum(g.get("netin", 0) + g.get("netout", 0) for g in guests if g.get("status") == "running")
    rate = None
    if CLUSTER["prev_net"]:
        pt, pn = CLUSTER["prev_net"]
        if now - pt > 0.5 and net >= pn: rate = (net - pn) / (now - pt)
    CLUSTER["prev_net"] = (now, net)
    return {
        "time": int(now),
        "nodes_online": len(on), "nodes_total": len(nodes),
        "cpu_pct": round(100 * cpu_used / cpus, 1) if cpus else 0, "cpus": cpus,
        "mem_used": sum(n.get("mem", 0) for n in on), "mem_total": sum(n.get("maxmem", 0) for n in on),
        "disk_used": disk_used, "disk_total": disk_total,
        "net_bps": rate,
        "guests_running": sum(g.get("status") == "running" for g in guests), "guests_total": len(guests),
        "doom_running": sum(g.get("status") == "running" and "doomwall" in (g.get("tags") or "") for g in guests),
        "per_node": [{"name": n["node"], "online": n.get("status") == "online", "cpu_pct": round(100 * n.get("cpu", 0), 1),
                      "cpus": n.get("maxcpu", 0), "mem_used": n.get("mem", 0), "mem_total": n.get("maxmem", 0),
                      "guests": sum(g.get("node") == n["node"] and g.get("status") == "running" for g in guests),
                      "doom": sum(g.get("node") == n["node"] and g.get("status") == "running" and "doomwall" in (g.get("tags") or "") for g in guests)}
                     for n in sorted(nodes, key=lambda n: n["node"])],
    }


async def cluster_info():
    if CLUSTER["lock"] is None: CLUSTER["lock"] = asyncio.Lock()
    async with CLUSTER["lock"]:              # many viewers -> still at most one pvesh call every 1.5 s
        now = time.time()
        if CLUSTER["data"] is None or now - CLUSTER["t"] >= 1.5:
            try:
                CLUSTER["data"] = cluster_summary(await cluster_raw(), now)
            except Exception as e:
                CLUSTER["data"] = {"error": str(e) or "pvesh not available (not on a Proxmox node?)"}
            CLUSTER["t"] = now
        return CLUSTER["data"]


# ---------- rounds: Last Bot Standing (respawn off, one winner) or Endless (dead bots reboot).
# State is saved so a dashboard restart still shows the last winner, an endless wall, or "press START ROUND".
ROUND = {"state": "idle", "mode": "lbs", "started": 0, "ended": 0, "winner": None, "tie": False,
         "alive": 0, "total": 0, "pa": 180, "sa": 420, "task": None, "seq": 0}
ROUND_FILE = os.path.join(HERE, "round.json")


async def poke(c, url):
    try:
        r, w = await asyncio.wait_for(asyncio.open_connection(c["ip"], int(c.get("port", STATE["default_port"]))), 2)
        w.write(("GET %s HTTP/1.0\r\n\r\n" % url).encode()); await w.drain()
        await asyncio.wait_for(r.read(200), 2); w.close(); return 1
    except Exception:
        return 0


def save_round():
    d = {k: ROUND[k] for k in ROUND if k != "task"}
    try:
        tmp = ROUND_FILE + ".tmp"
        with open(tmp, "w") as f: json.dump(d, f)
        os.replace(tmp, ROUND_FILE)
    except Exception as e:
        print("could not save round state:", e, flush=True)


def load_round():
    try:
        with open(ROUND_FILE) as f: d = json.load(f)
    except Exception:
        return
    for k, v in d.items():
        if k != "task" and k in ROUND: ROUND[k] = v
    # older saves with a typo'd mode are ignored; endless stays endless


def round_public():
    r = ROUND
    now = time.time()
    out = {k: r[k] for k in ("state", "mode", "winner", "tie", "alive", "total", "pa", "sa", "seq")}
    out["elapsed"] = round(((r["ended"] or now) - r["started"]) if r["started"] else 0, 1)
    out["started"] = r["started"]
    return out


async def round_start(q):
    lst = merged_list()["containers"]
    mode = q.get("mode", "lbs")
    if mode not in ("lbs", "endless"):
        return {"ok": False, "error": "mode must be lbs or endless"}
    try:
        pa = max(0, int(q.get("pa", 180))); sa = max(pa, int(q.get("sa", 420)))
        respawn = max(1, int(q.get("respawn", 12)))
    except ValueError:
        return {"ok": False, "error": "pa/sa/respawn must be numbers"}
    if ROUND["task"]: ROUND["task"].cancel(); ROUND["task"] = None
    sem = asyncio.Semaphore(128)
    async def one(c):
        if mode == "endless":
            url = "/newround?respawn=%d&pressure=0" % respawn
        else:
            url = "/newround?respawn=0&pressure=1&pa=%d&sa=%d&protect=0" % (pa, sa)
        async with sem: return c["id"], await poke(c, url)
    res = dict(await asyncio.gather(*(one(c) for c in lst)))
    ROUND.update(state="running", mode=mode, started=time.time(), ended=0,
                 winner=None, tie=False, total=sum(res.values()), alive=sum(res.values()), pa=pa, sa=sa, seq=ROUND["seq"] + 1)
    if mode == "lbs":
        ROUND["task"] = asyncio.ensure_future(round_loop([c for c in lst if res.get(c["id"])], ROUND["seq"]))
    save_round()
    print("round %d started: %s, %d/%d games" % (ROUND["seq"], mode, sum(res.values()), len(lst)), flush=True)
    return {"ok": True, "started": sum(res.values()), "total": len(lst), "mode": mode}


async def round_join(q):
    """Poke only the given container IDs into the current round. Endless: they respawn and show ALIVE.
    Last Bot Standing mid-round is best-effort (same pressure clock, respawn off). No-op if no round is running."""
    if ROUND.get("state") != "running":
        return {"ok": True, "joined": 0, "reason": "no running round"}
    raw = q.get("ids") or q.get("id") or ""
    want = set()
    for part in raw.replace(";", ",").split(","):
        part = part.strip()
        if part.isdigit():
            want.add(int(part))
    if not want:
        return {"ok": False, "error": "ids required"}
    by_id = {int(c["id"]): c for c in merged_list()["containers"]}
    lst = [by_id[i] for i in sorted(want) if i in by_id]
    if not lst:
        return {"ok": False, "error": "none of those ids are on the wall yet"}
    mode = ROUND.get("mode") or "lbs"
    pa, sa = int(ROUND.get("pa") or 180), int(ROUND.get("sa") or 420)
    if mode == "endless":
        url = "/newround?respawn=12&pressure=0"
    else:
        url = "/newround?respawn=0&pressure=1&pa=%d&sa=%d&protect=0" % (pa, sa)
    sem = asyncio.Semaphore(64)
    async def one(c):
        async with sem:
            return c["id"], await poke(c, url)
    res = dict(await asyncio.gather(*(one(c) for c in lst)))
    n = sum(res.values())
    ROUND["total"] = int(ROUND.get("total") or 0) + n
    ROUND["alive"] = int(ROUND.get("alive") or 0) + n
    save_round()
    print("round %s: joined %d/%d new bots" % (mode, n, len(lst)), flush=True)
    return {"ok": True, "joined": n, "tried": len(lst), "mode": mode}


async def round_loop(players, seq):
    sem = asyncio.Semaphore(64)
    out, off_since = set(), {}
    last_alive = [c["id"] for c in players]
    byid = {c["id"]: c for c in players}
    async def one(c):
        async with sem: return await status_of(c)
    await asyncio.sleep(3)                       # let every game load the new map
    try:
        while ROUND["seq"] == seq and ROUND["state"] == "running":
            res = dict(await asyncio.gather(*(one(c) for c in players)))
            now = time.time()
            for cid, st in res.items():
                if not st.get("on"):
                    off_since.setdefault(cid, now)
                    if now - off_since[cid] > 10: out.add(cid)       # crashed / stopped for 10 s: out of the round
                    continue
                off_since.pop(cid, None)
                if st.get("dead"): out.add(cid)
                elif cid in out:                                      # came back (restart) -> it is still out
                    asyncio.ensure_future(poke(byid[cid], "/eliminate"))
            alive = [cid for cid in byid if cid not in out]
            ROUND["alive"] = len(alive)
            save_round()
            if len(alive) <= 1:
                if alive: win, tie = alive[0], False
                else: win, tie = random.choice(last_alive), True
                ROUND.update(state="over", winner=win, tie=tie, ended=now, alive=1)
                save_round()
                await poke(byid[win], "/protect")   # the champion stays standing until START ROUND
                print("round %d over: CT %d wins after %.0f s%s" % (seq, win, now - ROUND["started"], " (tie broken)" if tie else ""), flush=True)
                break
            last_alive = alive
            await asyncio.sleep(1)
    finally:
        if ROUND["seq"] == seq: ROUND["task"] = None


# ---------- whole-wall summary (for paged walls: header counts cover ALL containers, not just this page) ----------
SUMMARY = {"data": {}, "t": 0, "asked": 0, "task": None}


async def status_of(c):
    try:
        r, w = await asyncio.wait_for(asyncio.open_connection(c["ip"], int(c.get("port", STATE["default_port"]))), 2)
        w.write(b"GET /status HTTP/1.0\r\n\r\n"); await w.drain()
        raw = await asyncio.wait_for(r.read(4096), 2); w.close()
        st = json.loads(raw.split(b"\r\n\r\n", 1)[1])
        return c["id"], {"on": 1, "dead": st.get("dead", 0), "ctrl": st.get("ctrl"), "respawn": st.get("respawn"),
                         "kills": st.get("kills", 0), "map": st.get("map", ""), "node": c.get("node"), "ip": c.get("ip")}
    except Exception:
        return c["id"], {"on": 0, "node": c.get("node"), "ip": c.get("ip")}


async def summary_loop():
    sem = asyncio.Semaphore(64)
    async def one(c):
        async with sem: return await status_of(c)
    while time.time() - SUMMARY["asked"] < 30:          # only works while someone is looking
        res = await asyncio.gather(*(one(c) for c in merged_list()["containers"]))
        SUMMARY["data"] = dict(res); SUMMARY["t"] = time.time()
        await asyncio.sleep(2)
    SUMMARY["task"] = None


# ---------- /mux: ONE browser WebSocket carrying every tile (browsers cap WebSockets at ~200-255) ----------
WS_GUID = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def ws_frame(opcode, payload, mask=False):
    n = len(payload)
    head = bytes([0x80 | opcode])
    mbit = 0x80 if mask else 0
    if n < 126: head += bytes([mbit | n])
    elif n < 65536: head += bytes([mbit | 126]) + struct.pack(">H", n)
    else: head += bytes([mbit | 127]) + struct.pack(">Q", n)
    if not mask: return head + payload
    key = os.urandom(4)
    return head + key + bytes(b ^ key[i % 4] for i, b in enumerate(payload))


async def ws_read(r):
    h = await r.readexactly(2)
    op, n, masked = h[0] & 0x0F, h[1] & 0x7F, h[1] & 0x80
    if n == 126: n = struct.unpack(">H", await r.readexactly(2))[0]
    elif n == 127: n = struct.unpack(">Q", await r.readexactly(8))[0]
    key = await r.readexactly(4) if masked else None
    data = await r.readexactly(n)
    if key: data = bytes(b ^ key[i % 4] for i, b in enumerate(data))
    return op, data


class Hub:
    """ONE upstream connection per container per quality profile, shared by every browser tab that wants it.
    The browser opens a single /mux WebSocket (Chrome/Brave allow only ~30 WebSockets per host here) and says which
    containers it is showing; this server fans the video out. Many tabs cost one upstream connection per container."""
    def __init__(s, fps, q, sc):
        s.settings = f"fps {fps}\nq {q}\ns {sc}".encode()
        s.clients = {}; s.tasks = {}; s.last_status = {}

    def wanted(s, cid):
        return any(cid in ids for ids in s.clients.values())

    def push(s, cid, kind, data):
        if kind == 1: s.last_status[cid] = data
        if kind == 3: s.last_status.pop(cid, None)
        frame = ws_frame(2, struct.pack(">I", cid) + bytes([kind]) + data)
        for w, ids in list(s.clients.items()):
            if w.is_closing(): s.clients.pop(w, None); continue
            if cid not in ids: continue
            if kind == 2 and w.transport.get_write_buffer_size() > 4 << 20: continue   # slow browser: drop video, keep status
            w.write(frame)

    async def upstream(s, c):
        cid = int(c["id"])
        while s.wanted(cid):
            try:
                r, w = await asyncio.wait_for(asyncio.open_connection(c["ip"], int(c.get("port", STATE["default_port"]))), 3)
                key = base64.b64encode(os.urandom(16)).decode()
                w.write((f"GET /ws HTTP/1.1\r\nHost: {c['ip']}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                         f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
                resp = await asyncio.wait_for(r.readuntil(b"\r\n\r\n"), 5)
                if b" 101 " not in resp.split(b"\r\n", 1)[0]: raise ConnectionError("no upgrade")
                w.write(ws_frame(1, s.settings, mask=True)); await w.drain()
                while s.wanted(cid):
                    op, data = await asyncio.wait_for(ws_read(r), 10)
                    if op == 8: break
                    if op == 1: s.push(cid, 1, data)
                    elif op == 2: s.push(cid, 2, data)
                w.close()
            except asyncio.CancelledError:
                raise
            except Exception:
                pass
            if s.wanted(cid): s.push(cid, 3, b"")
            for _ in range(10):
                if not s.wanted(cid): break
                await asyncio.sleep(0.5)
        s.tasks.pop(cid, None)

    def subscribe(s, w, ids):
        s.clients[w] = ids
        by_id = {int(c["id"]): c for c in merged_list()["containers"]}
        for cid in ids:
            if cid in s.last_status:
                w.write(ws_frame(2, struct.pack(">I", cid) + b"\x01" + s.last_status[cid]))
            if cid in by_id and cid not in s.tasks:
                s.tasks[cid] = asyncio.ensure_future(s.upstream(by_id[cid]))

    def leave(s, w):
        s.clients.pop(w, None)
        if not s.clients: s.last_status.clear()


HUBS = {}


async def mux(reader, writer, head, query):
    m = re.search(rb"(?i)sec-websocket-key:\s*(\S+)", head)
    if not m: return await send_simple(writer, "400 Bad Request", "text/plain", "websocket only")
    acc = base64.b64encode(hashlib.sha1(m.group(1) + WS_GUID).digest()).decode()
    writer.write(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                  f"Sec-WebSocket-Accept: {acc}\r\n\r\n").encode())
    q = parse_qs(query)
    prof = (max(1, min(10, int(q.get("fps", ["2"])[0]))), max(10, min(90, int(q.get("q", ["30"])[0]))), 2 if q.get("s", ["2"])[0] == "2" else 1)
    hub = HUBS.setdefault(prof, Hub(*prof))
    try:
        while True:       # the browser sends "ids 301,302,..." (what it is showing), pings and close
            op, data = await ws_read(reader)
            if op == 8: break
            if op == 9: writer.write(ws_frame(10, data))
            if op == 1 and data.startswith(b"ids "):
                hub.subscribe(writer, {int(x) for x in data[4:].decode().split(",") if x.strip().isdigit()})
    except Exception:
        pass
    hub.leave(writer)
    try: writer.close()
    except Exception: pass


def expand_range(spec):
    """'192.168.1.101-192.168.1.200' or '10.10.0.0/24' -> list of IP strings"""
    out = []
    for part in spec.split(","):
        part = part.strip()
        if "/" in part:
            out += [str(h) for h in ipaddress.ip_network(part, strict=False).hosts()]
        elif "-" in part:
            a, b = part.split("-")
            a = ipaddress.ip_address(a)
            b = ipaddress.ip_address(b) if "." in b else ipaddress.ip_address(".".join(str(a).split(".")[:3] + [b]))
            out += [str(ipaddress.ip_address(i)) for i in range(int(a), int(b) + 1)]
        elif part:
            out.append(part)
    return out


async def probe(ip, port):
    try:
        r, w = await asyncio.wait_for(asyncio.open_connection(ip, port), 1.0)
        w.write(b"GET /status HTTP/1.0\r\n\r\n")
        await w.drain()
        data = await asyncio.wait_for(r.read(4096), 1.5)
        w.close()
        body = data.split(b"\r\n\r\n", 1)[1]
        st = json.loads(body)
        return {"id": int(st["id"]), "ip": ip, "port": port}
    except Exception:
        return None


async def scanner(spec, port):
    ips = expand_range(spec)
    print(f"[dashboard] scanning {len(ips)} addresses on port {port} every 60 s")
    while True:
        sem = asyncio.Semaphore(64)

        async def one(ip):
            async with sem:
                return await probe(ip, port)
        found = [x for x in await asyncio.gather(*(one(i) for i in ips)) if x]
        STATE["scanned"] = {f["id"]: f for f in found}
        print(f"[dashboard] scan found {len(found)} DOOM containers")
        await asyncio.sleep(60)


async def main():
    try:   # many tiles = many sockets
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        resource.setrlimit(resource.RLIMIT_NOFILE, (min(hard, 65536) if hard != resource.RLIM_INFINITY else 65536, hard))
    except Exception: pass
    ap = argparse.ArgumentParser(description="DOOM WALL dashboard")
    ap.add_argument("--port", type=int, default=8080)
    ap.add_argument("--bind", default="0.0.0.0")
    ap.add_argument("--list", default=os.path.join(HERE, "containers.json"))
    ap.add_argument("--scan", help="IP range to scan, e.g. 192.168.1.101-192.168.1.200 or 10.10.0.0/24")
    ap.add_argument("--scan-port", type=int, default=8666)
    ap.add_argument("--cluster-json", help="testing: read cluster resources from this saved pvesh JSON instead of pvesh")
    a = ap.parse_args()
    CLUSTER["src"] = a.cluster_json
    STATE["list_path"] = os.path.abspath(a.list)
    load_list()
    load_round()
    if ROUND["state"] == "running" and ROUND.get("mode") == "lbs":
        lst = merged_list()["containers"]
        ROUND["task"] = asyncio.ensure_future(round_loop(lst, ROUND["seq"]))
        print("resumed round %d (%d left)" % (ROUND["seq"], ROUND.get("alive") or len(lst)), flush=True)
    elif ROUND["state"] == "running" and ROUND.get("mode") == "endless":
        print("endless wall still running", flush=True)
    elif ROUND["state"] == "over" and ROUND.get("winner"):
        print("last winner still shown: CT %s" % ROUND["winner"], flush=True)
    if a.scan:
        asyncio.ensure_future(scanner(a.scan, a.scan_port))
    srv = await asyncio.start_server(handle, a.bind, a.port, limit=1 << 20)
    print(f"[dashboard] open  http://localhost:{a.port}/  (or http://<this computer's IP>:{a.port}/)")
    async with srv:
        await srv.serve_forever()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
