const puppeteer = require('puppeteer-core');
const { execSync } = require('child_process');
const S = '/workspace/doom-wall/screens/';
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
(async () => {
  const b = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', headless: 'new',
    args: ['--no-sandbox'], defaultViewport: { width: 1920, height: 1080 } });
  const p = await b.newPage();
  await p.goto('http://localhost:8080/', { waitUntil: 'load' });
  await sleep(12000);
  console.log('online:', await p.$eval('#onlineCount', e => e.textContent), 'chips:', await p.$eval('#nodeChips', e => e.innerText.replace(/\n/g,' ')));
  await p.screenshot({ path: S + '10-grid-100-all-online.png' });
  console.log(execSync('python3 /tmp/cpu.py "100 tiles streaming to browser"').toString());
  // bytes/s estimate
  const bytes = await p.evaluate(async () => { let n=0; const t=[...window.doomwall.tiles.values()]; const h=t.map(x=>{const f=x.ws.onmessage; x.ws.onmessage=e=>{if(typeof e.data!=='string') n+=e.data.size; f(e);}; return f;}); await new Promise(r=>setTimeout(r,5000)); return n/5; });
  console.log('dashboard video bandwidth (100 tiles):', (bytes/1024).toFixed(0), 'KB/s');
  // simulate one container going offline -> NO SIGNAL
  const pid = require('fs').readFileSync('/workspace/doom-wall/.local-test/pids','utf8').split('\n')[36].trim();
  process.kill(+pid);
  await sleep(2500);
  await p.screenshot({ path: S + '08-grid-100-10x10-one-offline-no-signal.png' });
  const r = await p.$eval('.tile:nth-child(37)', e => { const b = e.getBoundingClientRect(); return {x:b.x, y:b.y, w:b.width, h:b.height}; });
  await p.screenshot({ path: S + '09-no-signal-closeup.png', clip: { x: r.x - r.w, y: r.y - r.h, width: r.w*3, height: r.h*3 } });
  await b.close();
})().catch(e => { console.error(e); process.exit(1); });
