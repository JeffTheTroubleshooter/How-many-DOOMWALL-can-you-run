const puppeteer = require('puppeteer-core');
const S = '/workspace/doom-wall/screens/';
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const cmd = (port, m) => new Promise((res) => { const ws = new WebSocket(`ws://127.0.0.1:${port}/ws`); ws.onopen = () => { ws.send(m); setTimeout(() => { ws.close(); res(); }, 150); }; });
(async () => {
  const b = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', headless: 'new', args: ['--no-sandbox'], defaultViewport: { width: 1600, height: 900 } });
  const p = await b.newPage(); await p.goto("http://localhost:8081/"); await sleep(3500);
  await Promise.all([...Array(11).keys()].map(i => cmd(19950 + i, 'die'))); 
  // keep CT 911 alive: give it god mode by re-newround? just screenshot fast
  await sleep(700);
  console.log('banner visible:', await p.$eval('#winner', e => !e.classList.contains('hidden')), '|', await p.$eval('#winner', e => e.innerText.replace(/\n/g,' ')));
  console.log('winner tiles:', await p.$$eval('.tile.winner', els => els.map(e => e.querySelector('.bar').innerText.replace(/\n/g,' '))));
  console.log('counts:', await p.evaluate(() => ['onlineCount','totalCount','deadCount'].map(i => document.getElementById(i).textContent).join('/')));
  await p.screenshot({ path: S + '16-winner-crowned.png' });
  await b.close();
})();
