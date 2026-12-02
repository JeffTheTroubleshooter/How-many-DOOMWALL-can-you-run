#!/usr/bin/env python3
"""Checks every tile through the dashboard (port 8080): video frame arrives, then Take Control on the first one."""
import base64, json, os, socket, struct, sys, time, urllib.request
DASH = sys.argv[1] if len(sys.argv) > 1 else "127.0.0.1:8080"
class WS:
    def __init__(s, path):
        h, p = DASH.split(":"); s.k = socket.create_connection((h, int(p)), 5); s.k.settimeout(5)
        key = base64.b64encode(os.urandom(16)).decode()
        s.k.sendall(f"GET {path} HTTP/1.1\r\nHost: {DASH}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n".encode())
        s.buf = b""
        while b"\r\n\r\n" not in s.buf: s.buf += s.k.recv(4096)
        head, s.buf = s.buf.split(b"\r\n\r\n", 1)
        assert b" 101 " in head.split(b"\r\n")[0], head[:80]
    def send(s, txt):
        d = txt.encode(); m = os.urandom(4)
        hdr = bytes([0x81, 0x80 | len(d)]) if len(d) < 126 else bytes([0x81, 0xFE]) + struct.pack(">H", len(d))
        s.k.sendall(hdr + m + bytes(b ^ m[i % 4] for i, b in enumerate(d)))
    def _need(s, n):
        while len(s.buf) < n: s.buf += s.k.recv(65536)
    def recv(s):
        s._need(2); op = s.buf[0] & 15; n = s.buf[1] & 127; pos = 2
        if n == 126: s._need(4); n = struct.unpack(">H", s.buf[2:4])[0]; pos = 4
        elif n == 127: s._need(10); n = struct.unpack(">Q", s.buf[2:10])[0]; pos = 10
        s._need(pos + n); data = s.buf[pos:pos + n]; s.buf = s.buf[pos + n:]
        return op, data
    def status(s, t=3):
        end = time.time() + t
        while time.time() < end:
            op, d = s.recv()
            if op == 1: return json.loads(d)
lst = json.load(urllib.request.urlopen(f"http://{DASH}/containers.json"))
ids = [c["id"] for c in lst["containers"]]
live = 0
live_ids = []
for cid in ids:
    try:
        w = WS(f"/ws/{cid}"); w.send("fps 5\nq 40")
        frames, st, t0 = 0, None, time.time()
        while time.time() - t0 < 3 and (frames < 3 or st is None):
            op, d = w.recv()
            if op == 2 and d[:2] == b"\xff\xd8": frames += 1
            elif op == 1: st = json.loads(d)
        ok = frames >= 3 and st
        live += bool(ok)
        if ok: live_ids.append(cid)
        print(f"CT {cid}: {'LIVE' if ok else 'NO SIGNAL'}  frames={frames} map={st and st['map']} ctrl={st and st['ctrl']} kills={st and st['kills']}")
        w.k.close()
    except Exception as e:
        print(f"CT {cid}: NO SIGNAL ({e})")
print(f"LIVE TILES: {live}/{len(ids)}")
cid = live_ids[0]   # stopped containers are skipped
w = WS(f"/ws/{cid}"); w.send("take\nfps 35\nq 75")
def fresh(): 
    t = time.time() + 1.2
    st = None
    while time.time() < t:
        op, d = w.recv()
        if op == 1: st = json.loads(d)
    return st
time.sleep(0.6); a = fresh() or w.status()
time.sleep(1.5); b = fresh() or w.status()
import math
print(f"Take Control on CT {cid}: ctrl={b['ctrl']}  bot idle check: moved {math.hypot(a['x']-b['x'], a['y']-b['y']):.0f} units in ~2s")
w.send("kd 172"); time.sleep(0.6); w.send("ku 172"); w.send("kd 173"); time.sleep(1.2); w.send("ku 173")
c = fresh()
print(f"Human input: angle {b['angle']} -> {c['angle']}, walked {math.hypot(b['x']-c['x'], b['y']-c['y']):.0f} units, dead={c['dead']}")
w.send("release"); time.sleep(0.5); d1 = fresh(); time.sleep(2); d2 = fresh()
print(f"After release (Esc): ctrl={d2['ctrl']}  bot moved {math.hypot(d1['x']-d2['x'], d1['y']-d2['y']):.0f} units in ~2s, same game: map {c['map']} -> {d2['map']}, tic {c['tic']} -> {d2['tic']}")
