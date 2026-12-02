// ALL view on the real wall with headless Firefox (separate temp profile): tile counts, screenshot, browser CPU load.
// usage: node all-view-firefox.js http://127.0.0.1:8080/ out.png
const puppeteer = require('puppeteer-core');
const fs = require('fs');
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const URL_ = process.argv[2] || 'http://127.0.0.1:8080/', OUT = process.argv[3] || 'all-view.png';
function tree(root) {            // pid + all descendants
  const kids = {}; for (const d of fs.readdirSync('/proc')) { if (!/^\d+$/.test(d)) continue;
    try { const st = fs.readFileSync(`/proc/${d}/stat`, 'utf8'); const pp = +st.slice(st.lastIndexOf(')') + 2).split(' ')[1]; (kids[pp] = kids[pp] || []).push(+d); } catch (_) {} }
  const out = [], q = [root]; while (q.length) { const p = q.pop(); out.push(p); q.push(...(kids[p] || [])); } return out;
}
function cpuTicks(pids) { let s = 0; for (const p of pids) { try { const f = fs.readFileSync(`/proc/${p}/stat`, 'utf8').slice(0).split(') ')[1].split(' '); s += +f[11] + +f[12]; } catch (_) {} } return s; }
function rssMB(pids) { let s = 0; for (const p of pids) { try { const m = fs.readFileSync(`/proc/${p}/status`, 'utf8').match(/VmRSS:\s+(\d+)/); if (m) s += +m[1]; } catch (_) {} } return (s / 1024).toFixed(0); }
(async () => {
  const b = await puppeteer.launch({ browser: 'firefox', executablePath: '/usr/bin/firefox', headless: true,
    defaultViewport: { width: 1920, height: 1080 }, args: ['--width=1920', '--height=1080'] });
  const pid = b.process().pid;
  try {
    const p = await b.newPage();
    await p.goto(URL_ + '?page=all', { waitUntil: 'load' });
    await sleep(25000);
    const info = () => p.evaluate(() => ({ tiles: document.querySelectorAll('.tile').length, live: document.querySelectorAll('.tile:not(.offline)').length,
      dead: document.querySelectorAll('.tile.dead').length, offline: document.querySelectorAll('.tile.offline').length,
      alive: document.getElementById('onlineCount').textContent, total: document.getElementById('totalCount').textContent,
      cols: getComputedStyle(document.getElementById('grid')).gridTemplateColumns.split(' ').length,
      tile: (() => { const r = document.querySelector('.tile').getBoundingClientRect(); return `${r.width.toFixed(0)}x${r.height.toFixed(0)}`; })(),
      cluster: document.getElementById('cluster').innerText.replace(/\s+/g, ' ') }));
    console.log('ALL view', JSON.stringify(await info()));
    const pids = tree(pid), t0 = cpuTicks(pids), w0 = Date.now(); await sleep(15000);
    const used = (cpuTicks(tree(pid)) - t0) / 100, wall = (Date.now() - w0) / 1000;
    console.log(`browser CPU (all Firefox processes): ${(100 * used / wall).toFixed(0)}% of one core (= ${(100 * used / wall / require('os').cpus().length).toFixed(1)}% of this ${require('os').cpus().length}-thread PC), RAM ${rssMB(tree(pid))} MB`);
    await p.screenshot({ path: OUT });
    // fps actually painted: count frame swaps on 20 tiles over 5 s
    const fps = await p.evaluate(async () => { const ts = [...document.querySelectorAll('.tile img')].slice(0, 300); const c = new Map(ts.map(i => [i, 0]));
      const obs = new MutationObserver((ms) => ms.forEach(m => c.set(m.target, c.get(m.target) + 1))); ts.forEach(i => obs.observe(i, { attributes: true, attributeFilter: ['src'] }));
      await new Promise(r => setTimeout(r, 5000)); obs.disconnect(); const v = [...c.values()]; return (v.reduce((a, b) => a + b, 0) / v.length / 5).toFixed(2); });
    console.log('average frames/s per tile on screen:', fps);
    console.log('after', JSON.stringify(await info()));
  } finally { await b.close(); }
})();
