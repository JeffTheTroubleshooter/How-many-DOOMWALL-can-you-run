const puppeteer = require('puppeteer-core'); const http=require('http');
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const status = (port) => new Promise((res) => http.get(`http://127.0.0.1:${port}/status`, r => { let d=''; r.on('data', c => d+=c); r.on('end', () => res(JSON.parse(d))); }));
(async () => {
  const b = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', headless: 'new', args: ['--no-sandbox'], defaultViewport: { width: 1280, height: 720 } });
  const p = await b.newPage();
  await p.goto('http://localhost:8080/?control=104');
  await sleep(4000);
  const a = await status(18703);
  for (let i=0;i<20;i++){ await p.evaluate(() => window.doomwall.send('m 150 0')); await sleep(30); }
  await sleep(300);
  const c = await status(18703);
  console.log('dead', a.dead, a.map, 'ctrl', a.ctrl, '-> mouse turn: angle', a.angle, '->', c.angle);
  await p.click('#vImg'); await sleep(300);
  console.log('pointer locked:', await p.evaluate(() => !!document.pointerLockElement));
  await b.close();
})();
