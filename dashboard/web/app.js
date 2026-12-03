// DOOM WALL dashboard - plain JavaScript, no build step.
(() => {
  const $ = (id) => document.getElementById(id);
  const grid = $("grid");
  const params = new URLSearchParams(location.search);
  const PALETTE = ["#39ff14", "#00e5ff", "#ffb300", "#ff4081", "#b388ff", "#ff6e40", "#76ff03", "#18ffff"];
  const DOOM_KEYS = {
    ArrowUp: 173, ArrowDown: 175, ArrowLeft: 172, ArrowRight: 174,
    KeyW: 173, KeyS: 175, KeyA: 160, KeyD: 161, Comma: 160, Period: 161,
    ControlLeft: 163, ControlRight: 163, KeyF: 163,
    Space: 162, KeyE: 162,
    ShiftLeft: 182, ShiftRight: 182, AltLeft: 184, AltRight: 184,
    Enter: 13, Tab: 9, KeyY: 121, KeyN: 110, Minus: 45, Equal: 61, Backspace: 127,
    Digit1: 49, Digit2: 50, Digit3: 51, Digit4: 52, Digit5: 53, Digit6: 54, Digit7: 55,
  };
  let list = { containers: [], nodes: [] };
  let compact = false;
  // the wall always shows every tile (the old paged view is gone; ?page=all still works)
  let allContainers = [];
  const tiles = new Map();           // id -> tile object
  let nodeColors = {};
  let nodeAlive = {};                // per-node [alive, total] for the cluster popup
  let roundState = null;
  let selected = null, controlling = null, enteredFullscreen = false;
  const pressed = new Set();
  let mouseDx = 0, mouseBtn = 0, mouseBtnSent = 0;

  function gridParams() {
    const g = list.grid || {};
    const n = tiles.size;
    return {
      fps: g.fps || (n <= 16 ? 10 : n <= 49 ? 6 : n <= 100 ? 4 : n <= 200 ? 3 : 2),
      q: g.quality || (n <= 16 ? 55 : n <= 49 ? 45 : n <= 100 ? 38 : 30),
      s: g.scale || (n <= 100 ? 1 : 2),          // 2 = half resolution (160x100) for very small tiles
    };
  }
  const gridCmd = () => { const p = gridParams(); return `fps ${p.fps}\nq ${p.q}\ns ${p.s}`; };

  // ---------- NO SIGNAL static ----------
  const NOISE_W = 80, NOISE_H = 60, noiseFrames = [];
  for (let f = 0; f < 6; f++) {
    const d = new ImageData(NOISE_W, NOISE_H);
    for (let i = 0; i < d.data.length; i += 4) { const v = Math.random() * 200 | 0; d.data[i] = d.data[i + 1] = d.data[i + 2] = v; d.data[i + 3] = 255; }
    noiseFrames.push(d);
  }
  let noiseIdx = 0;
  setInterval(() => {
    noiseIdx = (noiseIdx + 1) % noiseFrames.length;
    if (compact) return;                                   // ALL view: static is not drawn
    for (const t of tiles.values()) if (!t.online || t.dead) t.ctx.putImageData(noiseFrames[(noiseIdx + t.id) % noiseFrames.length], 0, 0);
  }, 120);

  // ---------- tiles ----------
  function makeTile(c) {
    const el = document.createElement("div");
    el.className = "tile offline";
    el.innerHTML = `<img alt=""><canvas width="${NOISE_W}" height="${NOISE_H}"></canvas>
      <div class="bar"><span class="id"></span><span class="ip"></span></div><span class="cn"></span><span class="dl"></span>
      <div class="nosig">NO SIGNAL</div>
      <div class="foot"><span class="live">LIVE</span><span class="who">BOT</span><span class="ts"></span></div>
      <div class="take"><button>TAKE CONTROL</button><span class="close">click outside to cancel</span></div>`;
    const t = { id: c.id, c, el, img: el.querySelector("img"), ctx: el.querySelector("canvas").getContext("2d"),
      who: el.querySelector(".who"), nosig: el.querySelector(".nosig"), dead: false, ts: el.querySelector(".ts"), ws: null, online: false, lastFrame: 0, status: {}, url: null, retry: null };
    updateTileInfo(t, c);
    el.addEventListener("click", (e) => {
      if (e.target.tagName === "BUTTON") { e.stopPropagation(); takeControl(t); return; }
      e.stopPropagation(); select(selected === t ? null : t);
    });
    el.addEventListener("dblclick", (e) => { e.stopPropagation(); takeControl(t); });
    if (!muxMode) connect(t);
    return t;
  }
  function updateTileInfo(t, c) {
    t.c = c;
    t.el.querySelector(".id").textContent = `CT ${c.id}`;
    t.el.querySelector(".cn").textContent = c.id;
    const port = c.port && c.port !== (list.port || 8666) ? `:${c.port}` : "";
    t.el.querySelector(".ip").textContent = (c.ip || "?.?.?.?") + port;
    t.el.style.setProperty("--c", nodeColors[c.node] || "#555");
    t.el.title = `Container ${c.id} on ${c.node || "?"} - ${c.ip}`;
  }
  function connect(t) {
    clearTimeout(t.retry);
    const ws = new WebSocket(`${location.protocol === "https:" ? "wss" : "ws"}://${location.host}/ws/${t.id}`);
    ws.binaryType = "blob";
    t.ws = ws;
    ws.onopen = () => ws.send(controlling === t ? "take\nfps 35\nq 75\ns 1" : gridCmd());
    ws.onmessage = (e) => {
      if (typeof e.data === "string") { try { onStatus(t, JSON.parse(e.data)); } catch (_) {} return; }
      onFrame(t, e.data);
    };
    ws.onclose = () => {
      if (t.ws === ws) t.ws = null;
      if (muxMode && controlling !== t) return;          // ALL view: the shared /mux connection feeds this tile
      setOnline(t, false);
      if (tiles.get(t.id) === t) t.retry = setTimeout(() => connect(t), 4000 + Math.random() * 3000);
    };
  }
  function onFrame(t, blob) {
    t.lastFrame = performance.now();
    if (!t.online) setOnline(t, true);
    if (t.dead && controlling !== t) return;             // dead bot = signal lost, keep the static
    if (t.busy && controlling !== t) return;             // decoder still busy: drop this frame
    const url = URL.createObjectURL(blob);
    t.busy = true;
    t.img.onload = t.img.onerror = () => { t.busy = false; if (t.url) URL.revokeObjectURL(t.url); t.url = url; };
    t.img.src = url;
    if (controlling === t) $("vImg").src = url;
  }

  // ---------- ALL view: one shared WebSocket for every tile (browsers allow only ~200-255 WebSockets) ----------
  let muxMode = false, muxWs = null, muxRetry = null, muxKeyNow = "";
  const MUX_MIN = 21;                         // more tiles than this: one shared connection (browsers allow only ~30 WebSockets per host)
  const dec = new TextDecoder();
  function startMux() {
    if (muxWs) return;
    const g = gridParams();
    const ws = new WebSocket(`${location.protocol === "https:" ? "wss" : "ws"}://${location.host}/mux?fps=${g.fps}&q=${g.q}&s=${g.s}`);
    ws.binaryType = "arraybuffer"; muxWs = ws;
    ws.onopen = () => ws.send("ids " + [...tiles.keys()].join(","));
    ws.onmessage = (e) => {
      const dv = new DataView(e.data), id = dv.getUint32(0), type = dv.getUint8(4), t = tiles.get(id);
      if (!t || (controlling === t)) return;
      if (type === 1) { try { onStatus(t, JSON.parse(dec.decode(new Uint8Array(e.data, 5)))); } catch (_) {} }
      else if (type === 2) onFrame(t, new Blob([new Uint8Array(e.data, 5)], { type: "image/jpeg" }));
      else if (type === 3 && t.online) setOnline(t, false);
    };
    ws.onclose = () => { if (muxWs === ws) muxWs = null; if (muxMode) muxRetry = setTimeout(startMux, 3000); };
  }
  function stopMux() { clearTimeout(muxRetry); if (muxWs) { const w = muxWs; muxWs = null; w.close(); } }
  function render(t) {
    t.el.classList.toggle("offline", !t.online);
    t.el.classList.toggle("dead", t.online && t.dead);
    t.nosig.innerHTML = !t.online ? "NO SIGNAL" : t.dead ? `SIGNAL LOST<small>\u2620 DEAD \u00b7 DEATHS ${t.status.deaths || 0}${t.status.respawn_in >= 0 ? " \u00b7 REBOOT IN " + t.status.respawn_in + "s" : ""}</small>` : "";
  }
  function setOnline(t, on) { t.online = on; if (!on) { t.dead = false; t.who.textContent = "OFFLINE"; t.who.classList.remove("human"); } render(t); updateCounts(); }
  function onStatus(t, st) {
    t.status = st;
    t.lastFrame = performance.now();
    if (!t.online) setOnline(t, true);
    const wasDead = t.dead;
    t.dead = !!st.dead && st.ctrl === "bot";            // a dead bot shows SIGNAL LOST; a human in control sees the game
    const w = st.dead ? "DEAD" : st.ctrl === "bot" ? "BOT" : st.ctrl === "you" ? "YOU" : "HUMAN";
    t.who.textContent = `${w} · ${st.map}`;
    t.who.classList.toggle("dead", !!st.dead);
    if (t.dead !== wasDead || t.dead) { render(t); updateCounts(); }
    if (controlling === t) $("vDead").classList.toggle("hidden", !st.dead);
    t.who.classList.toggle("human", st.ctrl !== "bot");
    if (controlling === t) $("vMap").textContent = `${st.map} · HP ${st.health} · KILLS ${st.kills}`;
  }

  function select(t) {
    if (selected) selected.el.classList.remove("selected");
    selected = t;
    if (t) t.el.classList.add("selected");
  }
  document.addEventListener("click", () => { if (!controlling) select(null); });

  // ---------- layout ----------
  function layout() {
    const n = Math.max(tiles.size, 1);
    const gap = compact ? 1 : 3;
    const W = grid.clientWidth - 2 * gap, H = grid.clientHeight - 2 * gap;
    let best = { cols: 1, w: 0 };
    for (let cols = 1; cols <= n; cols++) {
      const rows = Math.ceil(n / cols);
      const w = Math.min((W - gap * (cols - 1)) / cols, ((H - gap * (rows - 1)) / rows) * 4 / 3);
      if (w > best.w) best = { cols, w };
    }
    // a perfect square (100 -> 10x10) reads best on camera; use it unless it costs >20% tile size
    const sq = Math.round(Math.sqrt(n)), forced = +params.get("cols") || (list.columns | 0);
    const sizeFor = (cols) => { const rows = Math.ceil(n / cols); return Math.min((W - gap * (cols - 1)) / cols, ((H - gap * (rows - 1)) / rows) * 4 / 3); };
    if (forced) best = { cols: forced, w: sizeFor(forced) };
    else if (sq * sq === n && sizeFor(sq) >= best.w * 0.8) best = { cols: sq, w: sizeFor(sq) };
    grid.style.gridTemplateColumns = `repeat(${best.cols}, ${Math.floor(best.w)}px)`;
    grid.style.setProperty("--fs", `${Math.max(8, Math.min(15, best.w / 17)).toFixed(1)}px`);
  }
  addEventListener("resize", layout);

  // ---------- header ----------
  function updateCounts() {
    const ents = [];
    for (const t of tiles.values()) ents.push({ id: t.id, node: t.c.node, ip: t.c.ip, on: t.online, dead: t.dead, respawn: t.status.respawn, kills: t.status.kills, map: t.status.map, t });
    let alive = 0, dead = 0, off = 0; const per = {};
    for (const e of ents) {
      const n = e.node || "?"; per[n] = per[n] || [0, 0]; per[n][1]++;
      if (!e.on) off++; else if (e.dead) dead++; else { alive++; per[n][0]++; }
    }
    $("onlineCount").textContent = alive; $("totalCount").textContent = ents.length;
    $("deadCount").textContent = dead; $("offCount").textContent = off;
    // Last Bot Standing: the dashboard server runs the round and decides the winner (ties broken there too)
    let winner = null;
    if (roundState && roundState.state === "over" && roundState.winner != null) {
      const w = roundState.winner, t = tiles.get(w), e = ents.find((x) => x.id === w) || { id: w };
      winner = { id: w, t, ip: e.ip || (t && t.c.ip) || "", node: e.node || (t && t.c.node) || "", kills: e.kills, map: e.map };
    }
    for (const t of tiles.values()) t.el.classList.toggle("winner", !!winner && winner.id === t.id);
    $("winner").classList.toggle("hidden", !winner);
    if (winner) {
      $("winnerId").textContent = `CT ${winner.id} \u00b7 ${fmtDur(roundState.elapsed)}`;
      $("winnerSub").textContent = `${winner.node || ""} \u00b7 ${winner.ip} \u00b7 ${winner.kills || 0} KILLS \u00b7 BEAT ${roundState.total - 1} BOTS`;
    }
    const showIdle = !winner && !(roundState && roundState.state === "running");
    $("idle").classList.toggle("hidden", !showIdle);
    const newTop = (winner || ($("idle") && !$("idle").classList.contains("hidden"))) ? "92px" : "52px";
    if (grid.style.top !== newTop) { grid.style.top = newTop; layout(); }
    nodeAlive = per;
    if (typeof renderPanel === "function") renderPanel();
  }
  function pad(n) { return String(n).padStart(2, "0"); }
  setInterval(() => {
    const d = new Date();
    const date = `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`, time = `${d.getHours() % 12 || 12}:${pad(d.getMinutes())}:${pad(d.getSeconds())} ${d.getHours() < 12 ? "AM" : "PM"}`;
    $("clockDate").textContent = date; $("clockTime").textContent = time;
    const now = performance.now();
    for (const t of tiles.values()) {
      t.ts.textContent = time;
      if (t.online && now - t.lastFrame > 6000) setOnline(t, false);   // frozen stream = signal lost
    }
  }, 500);

  // ---------- container list ----------
  let listSig = "";
  async function loadList() {
    try {
      const r = await fetch("containers.json", { cache: "no-store" });
      list = await r.json();
    } catch (_) { return; }
    const sig = (list.containers || []).map((c) => c.id + ":" + (c.ip || "") + ":" + (c.node || "")).join(",");
    if (sig && sig === listSig) return;
    listSig = sig;
    nodeColors = {};
    (list.nodes || []).forEach((n, i) => nodeColors[n.name] = n.color || PALETTE[i % PALETTE.length]);
    let i = Object.keys(nodeColors).length;
    for (const c of list.containers) if (c.node && !nodeColors[c.node]) nodeColors[c.node] = PALETTE[i++ % PALETTE.length];
    if (list.title) document.querySelector(".brand b").textContent = list.title;
    const all = list.containers.slice().sort((a, b) => a.id - b.id);
    allContainers = all;
    const shown = all;                                     // always the whole wall
    const wantMux = shown.length >= MUX_MIN;
    const muxKey = "all:" + shown.length;
    compact = shown.length > 100;                          // big wall: picture only, tiny labels
    document.body.classList.toggle("compact", compact);
    if (wantMux !== muxMode) {
      muxMode = wantMux;
      if (muxMode) { for (const t of tiles.values()) if (t.ws && controlling !== t) t.ws.close(); }
      else { stopMux(); for (const t of tiles.values()) if (!t.ws) connect(t); }
    }
    const seen = new Set();
    for (const c of shown) {
      seen.add(c.id);
      if (tiles.has(c.id)) updateTileInfo(tiles.get(c.id), c);
      else tiles.set(c.id, makeTile(c));
    }
    for (const [id, t] of tiles) if (!seen.has(id)) { t.ws && t.ws.close(); t.el.remove(); tiles.delete(id); }
    const order = [...tiles.values()].sort((a, b) => a.id - b.id);
    order.forEach((t) => grid.appendChild(t.el));
    if (muxMode) { if (muxWs && muxKeyNow !== muxKey) stopMux(); muxKeyNow = muxKey; startMux(); }
    else for (const t of tiles.values()) send(t, gridCmd());
    layout(); updateCounts();
  }

  // ---------- take control ----------
  function send(t, msg) { if (t && t.ws && t.ws.readyState === 1) t.ws.send(msg); }
  function takeControl(t) {
    if (!t.online) return;
    if (controlling && controlling !== t) releaseControl();
    controlling = t; select(null);
    const v = $("viewer");
    v.classList.remove("hidden");
    v.style.setProperty("--c", nodeColors[t.c.node] || "#39ff14");
    $("vId").textContent = `CT ${t.id}`;
    $("vIp").textContent = t.c.ip;
    $("vNode").textContent = t.c.node || "";
    $("vMap").textContent = t.status.map || "";
    if (t.url) $("vImg").src = t.url;
    send(t, "take\nfps 35\nq 75\ns 1");
    if (!t.ws) connect(t);                               // ALL view: open a private connection just for playing
    enteredFullscreen = false;
    if (v.requestFullscreen) {
      v.requestFullscreen().then(() => { enteredFullscreen = true; }).catch(() => {});
    }
  }
  function releaseControl() {
    const t = controlling; if (!t) return;
    for (const k of pressed) send(t, `ku ${k}`);
    pressed.clear(); mouseBtn = 0;
    send(t, "release\n" + gridCmd());
    controlling = null;
    if (muxMode && t.ws) { const w = t.ws; setTimeout(() => { if (muxMode && controlling !== t) w.close(); }, 500); }
    $("vDead").classList.add("hidden");
    $("viewer").classList.add("hidden");
    if (document.pointerLockElement) document.exitPointerLock();
    if (document.fullscreenElement) document.exitFullscreen().catch(() => {});
  }
  document.addEventListener("fullscreenchange", () => {
    if (!document.fullscreenElement && controlling && enteredFullscreen) releaseControl();   // backed out -> bot
  });
  $("giveBack").addEventListener("click", (e) => { e.stopPropagation(); releaseControl(); });
  addEventListener("keydown", (e) => {
    if (!controlling) return;
    if (e.code === "Escape") { e.preventDefault(); releaseControl(); return; }
    const k = DOOM_KEYS[e.code];
    if (k) { e.preventDefault(); if (!e.repeat && !pressed.has(k)) { pressed.add(k); send(controlling, `kd ${k}`); } }
  });
  addEventListener("keyup", (e) => {
    if (!controlling) return;
    const k = DOOM_KEYS[e.code];
    if (k) { e.preventDefault(); if (pressed.has(k)) { pressed.delete(k); send(controlling, `ku ${k}`); } }
  });
  addEventListener("blur", () => { if (controlling) { for (const k of pressed) send(controlling, `ku ${k}`); pressed.clear(); } });
  addEventListener("beforeunload", () => releaseControl());

  // mouse: click the picture to lock the pointer, then move = turn, left button = fire
  $("vImg").addEventListener("click", () => { if (controlling && $("vImg").requestPointerLock) $("vImg").requestPointerLock(); });
  document.addEventListener("pointerlockchange", () => $("viewer").classList.toggle("locked", !!document.pointerLockElement));
  document.addEventListener("mousemove", (e) => { if (controlling && document.pointerLockElement) mouseDx += e.movementX * 4; });
  document.addEventListener("mousedown", (e) => { if (controlling && document.pointerLockElement && e.button === 0) mouseBtn = 1; });
  document.addEventListener("mouseup", (e) => { if (e.button === 0) mouseBtn = 0; });
  setInterval(() => {
    if (!controlling) return;
    if (mouseDx || mouseBtn !== mouseBtnSent) {
      send(controlling, `m ${Math.round(mouseDx)} ${mouseBtn}`);
      mouseDx = 0; mouseBtnSent = mouseBtn;
    }
  }, 28);

  // ---------- START ROUND (Last Bot Standing or Endless) ----------

  function fmtDur(s) { s = Math.max(0, Math.round(s || 0)); return `${Math.floor(s / 60)}:${pad(s % 60)}`; }
  async function pollRound() {
    try { roundState = await (await fetch("api/round", { cache: "no-store" })).json(); } catch (_) { return; }
    const r = roundState, el = $("roundInfo");
    if (r.mode === "endless" && r.state === "running") {
      el.innerHTML = `<b>ENDLESS</b> ${fmtDur(r.elapsed)}`; el.className = "endless";
    } else if (r.state === "running") {
      const phase = r.elapsed >= r.sa ? "SUDDEN DEATH" : r.elapsed >= r.pa ? "PRESSURE" : "LAST BOT STANDING";
      el.innerHTML = `<b>${phase}</b> ${fmtDur(r.elapsed)} \u00b7 <b>${r.alive}</b> LEFT`;
      el.className = r.elapsed >= r.sa ? "sudden" : r.elapsed >= r.pa ? "press" : "";
    } else if (r.state === "over") { el.innerHTML = `<b>ROUND OVER</b> ${fmtDur(r.elapsed)}`; el.className = "over"; }
    else el.className = "hidden";
    updateCounts();
  }
  setInterval(pollRound, 1000); pollRound();
  const pop = $("roundPop");
  $("startRound").addEventListener("click", () => { pop.classList.toggle("hidden"); $("rMsg").textContent = ""; });
  $("idle").addEventListener("click", () => { pop.classList.remove("hidden"); $("rMsg").textContent = ""; });
  $("rCancel").addEventListener("click", () => pop.classList.add("hidden"));
  document.querySelectorAll("input[name=rmode]").forEach((r) => r.addEventListener("change", () =>
    pop.classList.toggle("endless", document.querySelector("input[name=rmode]:checked").value === "endless")));
  $("rGo").addEventListener("click", async () => {
    const mode = document.querySelector("input[name=rmode]:checked").value;
    const q = new URLSearchParams({ mode });
    if (mode === "lbs") {
      q.set("pa", String(Math.round(parseFloat($("rPa").value || "3") * 60)));
      q.set("sa", String(Math.round(parseFloat($("rSa").value || "7") * 60)));
    }
    $("rMsg").textContent = "starting\u2026";
    try {
      const r = await (await fetch("api/round/start?" + q, { method: "POST" })).json();
      if (!r.ok) { $("rMsg").textContent = r.error || "failed"; return; }
      pop.classList.add("hidden");
    } catch (e) { $("rMsg").textContent = "dashboard not reachable"; return; }
    pollRound();
  });
  loadList();
  // ---------- live cluster resource bar (all Proxmox nodes added together) ----------
  const GB = 1073741824;
  const fmtB = (b) => b >= 1099511627776 ? (b / 1099511627776).toFixed(1) + "T" : (b / GB).toFixed(1) + "G";
  const fmtRate = (b) => b == null ? "…" : b >= 1048576 ? (b / 1048576).toFixed(1) + " MB/s" : (b / 1024).toFixed(0) + " KB/s";
  function bar(el, pct) { el.style.width = Math.min(100, pct).toFixed(1) + "%"; el.className = pct >= 90 ? "hot" : pct >= 75 ? "warn" : ""; }
  let clusterData = null;
  function renderPanel() {
    const d = clusterData; if (!d || !d.per_node) return;
    $("clPanel").innerHTML = `<table><tr><th>NODE</th><th>CPU</th><th>RAM</th><th>GUESTS</th><th>DOOM</th><th>ALIVE</th></tr>` +
      d.per_node.map((n) => {
        const a = nodeAlive[n.name] || [0, 0];
        return n.online
          ? `<tr><td style="color:${nodeColors[n.name] || "#fff"}">${n.name}</td><td><i><u style="width:${Math.min(100, n.cpu_pct)}%"></u></i>${n.cpu_pct.toFixed(0)}% of ${n.cpus}</td>` +
            `<td><i><u style="width:${(100 * n.mem_used / n.mem_total).toFixed(0)}%"></u></i>${fmtB(n.mem_used)} / ${fmtB(n.mem_total)}</td><td>${n.guests}</td><td>${n.doom}</td><td><b>${a[0]}</b>/${a[1]}</td></tr>`
          : `<tr><td>${n.name}</td><td colspan="5" class="off">OFFLINE</td></tr>`;
      }).join("") +
      `</table><div class="src">CPU/RAM from the Proxmox API · ALIVE is bots still playing on that node · every 2 s</div>`;
  }
  async function pollCluster() {
    try {
      const d = await (await fetch("api/cluster", { cache: "no-store" })).json();
      if (d.error) throw new Error(d.error);
      clusterData = d; $("cluster").classList.remove("err");
      $("clNodes").textContent = `${d.nodes_online}/${d.nodes_total}`;
      bar($("clCpuBar"), d.cpu_pct); $("clCpu").textContent = `${d.cpu_pct.toFixed(1)}% · ${d.cpus} thr`;
      const rp = 100 * d.mem_used / d.mem_total; bar($("clRamBar"), rp); $("clRam").textContent = `${fmtB(d.mem_used)} / ${fmtB(d.mem_total)}`;
      const dp = d.disk_total ? 100 * d.disk_used / d.disk_total : 0; bar($("clDskBar"), dp); $("clDsk").textContent = `${fmtB(d.disk_used)} / ${fmtB(d.disk_total)}`;
      $("clNet").textContent = fmtRate(d.net_bps); $("clGuests").textContent = `${d.guests_running} run · ${d.doom_running} doom`;
      renderPanel();
    } catch (e) { $("cluster").classList.add("err"); $("clNodes").textContent = "n/a"; $("cluster").title = "Cluster numbers unavailable: " + e.message; }
  }
  $("cluster").addEventListener("click", (e) => { if (!e.target.closest("#clPanel")) $("clPanel").classList.toggle("hidden"); });
  if (params.get("cluster") === "open") $("clPanel").classList.remove("hidden");
  pollCluster(); setInterval(pollCluster, 2000);

  setInterval(loadList, 2000);   // pick up newly added containers without a reload

  // test hooks: ?select=ID shows the button, ?control=ID takes control once it is online
  const autoSel = +params.get("select"), autoCtl = +params.get("control");
  if (autoSel || autoCtl) {
    const iv = setInterval(() => {
      const t = tiles.get(autoSel || autoCtl);
      if (t && t.online) { clearInterval(iv); autoCtl ? takeControl(t) : select(t); }
    }, 300);
  }
  window.doomwall = { tiles, takeControl, releaseControl, send: (m) => send(controlling, m) };
})();
