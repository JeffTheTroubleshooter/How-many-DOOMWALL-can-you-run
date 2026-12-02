const puppeteer = require('puppeteer-core'); const http = require('http');
const S = '/workspace/doom-wall/screens/';
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const status = (port) => new Promise((res) => http.get(`http://127.0.0.1:${port}/status`, r => { let d=''; r.on('data', c => d+=c); r.on('end', () => res(JSON.parse(d))); }));
const cmd = (port, m) => new Promise((res) => { const ws = new WebSocket(`ws://127.0.0.1:${port}/ws`); ws.onopen = () => { ws.send(m); setTimeout(() => { ws.close(); res(); }, 300); }; });
(async () => {
  const b = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', headless: 'new', args: ['--no-sandbox'], defaultViewport: { width: 1600, height: 900 } });
  const p = await b.newPage();
  await p.goto('http://localhost:8081/'); await sleep(6000);
  const hdr = () => p.evaluate(() => ['onlineCount','totalCount','deadCount','offCount'].map(i => document.getElementById(i).textContent).join(' / '));
  console.log('header alive/total/dead/off before:', await hdr());
  await p.screenshot({ path: S + '11-all-alive.png' });
  const base = (await status(19902)).deaths;
  await cmd(19902, 'take'); await cmd(19902, 'release');   // sanity: take/release no-ops
  // kill bots 702 and 705 (the "die" test command)
  await cmd(19902, 'die'); await cmd(19905, 'die');
  await sleep(1800);
  console.log('after die: status', JSON.stringify((await status(19902))).slice(0,150));
  console.log('header after death:', await hdr());
  console.log('tile 702 classes:', await p.$eval('.tile:nth-child(3)', e => e.className + ' | ' + e.querySelector('.nosig').innerText.replace(/\n/g,' ') + ' | ' + e.querySelector('.who').textContent + ' | ' + e.querySelector('.bar').innerText.replace(/\n/g,' ')));
  await p.screenshot({ path: S + '12-two-bots-dead-signal-lost.png' });
  const r = await p.$eval('.tile:nth-child(3)', e => { const b = e.getBoundingClientRect(); return {x:b.x,y:b.y,w:b.width,h:b.height}; });
  await p.screenshot({ path: S + '13-signal-lost-closeup.png', clip: { x: Math.max(0,r.x-r.w), y: Math.max(0,r.y-10), width: r.w*3, height: r.h+20 } });
  // wait for respawn (12s)
  for (let i = 0; i < 20; i++) { await sleep(1000); const s = await status(19902); if (!s.dead) { console.log(`bot respawned after ~${i+2}s: health ${s.health}, deaths ${s.deaths} (was ${base}), map ${s.map}`); break; } }
  await sleep(1500);
  console.log('header after respawn:', await hdr(), '| tile 702 class:', await p.$eval('.tile:nth-child(3)', e => e.className));
  // human takes control of 704 and dies
  await p.click('.tile:nth-child(5)'); await sleep(300); await p.click('.tile.selected .take button'); await sleep(1500);
  await cmd(19904, 'die'); await sleep(1500);
  console.log('human dead -> viewer overlay visible:', await p.$eval('#vDead', e => !e.classList.contains('hidden')), 'status', (await status(19904)).ctrl, (await status(19904)).dead);
  await p.screenshot({ path: S + '14-human-died-overlay.png' });
  await sleep(2500);
  await p.keyboard.down('Space'); await sleep(150); await p.keyboard.up('Space'); await sleep(1500);
  let s = await status(19904); console.log('after Space: ctrl', s.ctrl, 'dead', s.dead, 'health', s.health);
  console.log('overlay hidden again:', await p.$eval('#vDead', e => e.classList.contains('hidden')));
  // die again and hand back to bot with Esc -> bot stays dead for the delay, then respawns itself
  await cmd(19904, 'die').catch(()=>{});
  await p.evaluate(() => window.doomwall.send('die')).catch(()=>{});
  await sleep(500); await p.keyboard.press('Escape'); await sleep(1500);
  s = await status(19904); console.log('after Esc while dead: ctrl', s.ctrl, 'dead', s.dead, 'respawn_in', s.respawn_in);
  for (let i = 0; i < 20; i++) { await sleep(1000); s = await status(19904); if (!s.dead) { console.log('bot respawned itself after ~' + (i+2) + 's'); break; } }
  await b.close();
})().catch(e => { console.error(e); process.exit(1); });
