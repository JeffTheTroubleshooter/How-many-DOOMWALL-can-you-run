const puppeteer = require('puppeteer-core');
const http = require('http');
const S = '/workspace/doom-wall/screens/';
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const status = (port) => new Promise((res, rej) => http.get(`http://127.0.0.1:${port}/status`, r => { let d=''; r.on('data', c => d+=c); r.on('end', () => res(JSON.parse(d))); }).on('error', rej));
(async () => {
  const b = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', headless: 'new',
    args: ['--no-sandbox', '--window-size=1920,1080'], defaultViewport: { width: 1920, height: 1080 } });
  const p = await b.newPage();
  p.on('console', m => console.log('console:', m.text()));
  await p.goto('http://localhost:8080/', { waitUntil: 'load' });
  await sleep(7000);
  await p.screenshot({ path: S + '01-grid.png' });
  await sleep(2500);
  await p.screenshot({ path: S + '02-grid-2.5s-later.png' });
  const online = await p.$eval('#onlineCount', e => e.textContent);
  console.log('online tiles:', online);
  // select tile 101
  const tiles = await p.$$('.tile');
  await tiles[0].click();
  await sleep(600);
  await p.screenshot({ path: S + '03-tile-selected-take-control.png' });
  await p.click('.tile.selected .take button');
  await sleep(2000);
  const fs = await p.evaluate(() => !!document.fullscreenElement);
  console.log('fullscreen active:', fs);
  let st = await status(18700); console.log('after take:', st.ctrl, st.x, st.y, st.angle);
  // no keys pressed: bot must be idle -> position stays
  const a = await status(18700); await sleep(2000); const b2 = await status(18700);
  console.log('human idle 2s: moved', Math.hypot(a.x-b2.x, a.y-b2.y), 'turned', a.angle - b2.angle, 'ctrl', b2.ctrl);
  await p.screenshot({ path: S + '04-take-control-fullscreen.png' });
  // human input: turn left 0.7s then walk forward 1.5s
  await p.keyboard.down('ArrowLeft'); await sleep(700); await p.keyboard.up('ArrowLeft');
  const c = await status(18700);
  console.log('after ArrowLeft 0.7s: angle', b2.angle, '->', c.angle);
  await p.keyboard.down('KeyW'); await sleep(1500); await p.keyboard.up('KeyW');
  await p.keyboard.down('ControlLeft'); await sleep(400);
  await p.screenshot({ path: S + '05-human-playing-firing.png' });
  await p.keyboard.up('ControlLeft');
  const d = await status(18700);
  console.log('after W 1.5s: moved', Math.hypot(c.x-d.x, c.y-d.y));
  // back out with Esc (exits fullscreen) -> bot resumes
  await p.keyboard.press('Escape');
  await sleep(1500);
  const e = await status(18700); await sleep(2500); const f = await status(18700);
  console.log('after Esc: ctrl', e.ctrl, '-> moved in 2.5s:', Math.hypot(e.x-f.x, e.y-f.y), 'turned', e.angle - f.angle, 'map', e.map, f.map, 'tic', e.tic, f.tic);
  console.log('viewer hidden:', await p.$eval('#viewer', v => v.classList.contains('hidden')), 'fullscreen:', await p.evaluate(() => !!document.fullscreenElement));
  await p.screenshot({ path: S + '06-after-esc-bot-resumed.png' });
  // 100-tile layout check (same 12 streams repeated is not possible; just resize to show responsive layout)
  await p.setViewport({ width: 1280, height: 720 });
  await sleep(1500);
  await p.screenshot({ path: S + '07-grid-1280x720.png' });
  await b.close();
})().catch(e => { console.error(e); process.exit(1); });
