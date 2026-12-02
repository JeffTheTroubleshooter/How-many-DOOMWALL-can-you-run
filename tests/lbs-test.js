const puppeteer = require('puppeteer-core'); const http = require('http');
const S = '/workspace/doom-wall/screens/';
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const get = (port, path='/status') => new Promise((res) => http.get(`http://127.0.0.1:${port}${path}`, r => { let d=''; r.on('data', c => d+=c); r.on('end', () => res(d)); }));
const status = async (port) => JSON.parse(await get(port));
const cmd = (port, m) => new Promise((res) => { const ws = new WebSocket(`ws://127.0.0.1:${port}/ws`); ws.onopen = () => { ws.send(m); setTimeout(() => { ws.close(); res(); }, 250); }; });
(async () => {
  const b = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', headless: 'new', args: ['--no-sandbox'], defaultViewport: { width: 1600, height: 900 } });
  const p = await b.newPage();
  p.on('dialog', d => d.accept());
  await p.goto('http://localhost:8081/'); await sleep(5000);
  const hdr = () => p.evaluate(() => ['onlineCount','totalCount','deadCount'].map(i => document.getElementById(i).textContent).join('/') + ' winnerVisible=' + !document.getElementById('winner').classList.contains('hidden'));
  console.log('start (alive/total/dead):', await hdr());
  // kill 8 bots, wait 14s: they must STAY dead (respawn 0)
  for (let i = 0; i < 8; i++) await cmd(19950 + i, 'die');
  await sleep(2500); console.log('8 killed:', await hdr());
  await p.screenshot({ path: S + '15-last-bot-standing-8-dead.png' });
  await sleep(14000);
  const s0 = await status(19950); console.log('after 16s, CT900 still dead:', !!s0.dead, 'respawn setting', s0.respawn, 'respawn_in', s0.respawn_in);
  console.log('header:', await hdr());
  // kill 3 more -> 1 left
  for (let i = 8; i < 11; i++) await cmd(19950 + i, 'die');
  await sleep(2500);
  console.log('one left:', await hdr(), '| banner:', await p.$eval('#winner', e => e.innerText.replace(/\n/g, ' ')));
  console.log('winner tile:', await p.$$eval('.tile.winner', els => els.map(e => e.querySelector('.bar').innerText.replace(/\n/g, ' '))));
  await p.screenshot({ path: S + '16-winner-crowned.png' });
  // new round via the button
  await p.click('#newRound'); await sleep(4000);
  console.log('after NEW ROUND button:', await hdr());
  await p.screenshot({ path: S + '17-new-round-all-alive.png' });
  const out = await get(8081, '/api/newround').catch(() => ''); 
  await b.close();
})().catch(e => { console.error(e); process.exit(1); });
