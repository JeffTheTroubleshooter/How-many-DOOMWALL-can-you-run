// ALL view: every tile on one screen through ONE shared WebSocket (/mux); then Take Control + Esc in that view.
const puppeteer = require('puppeteer-core');
const S = process.env.SHOTS || '/workspace/doom-wall/screens/';
const URL_ = process.env.URL || 'http://localhost:8080/';
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
(async () => {
  const b = await puppeteer.launch({ executablePath: process.env.CHROME || '/usr/bin/google-chrome', headless: 'new',
    args: ['--no-sandbox', '--window-size=1920,1080'], defaultViewport: { width: 1920, height: 1080 } });
  const p = await b.newPage();
  const cdp = await p.target().createCDPSession(); await cdp.send('Performance.enable');
  await p.goto(URL_ + (URL_.includes('?') ? '&' : '?') + 'page=all' + (process.env.EXTRA || ''), { waitUntil: 'load' });
  await sleep(+(process.env.WARM || 15000));
  const info = () => p.evaluate(() => ({ tiles: document.querySelectorAll('.tile').length, live: document.querySelectorAll('.tile:not(.offline)').length,
    dead: document.querySelectorAll('.tile.dead').length, alive: document.getElementById('onlineCount').textContent, total: document.getElementById('totalCount').textContent,
    cols: getComputedStyle(document.getElementById('grid')).gridTemplateColumns.split(' ').length, tileW: document.querySelector('.tile').getBoundingClientRect().width.toFixed(0) }));
  console.log('ALL view', JSON.stringify(await info()));
  // browser CPU: renderer main-thread task time over 10 s
  const m = async () => Object.fromEntries((await cdp.send('Performance.getMetrics')).metrics.map(x => [x.name, x.value]));
  const a = await m(); await sleep(10000); const z = await m();
  const busy = (z.TaskDuration - a.TaskDuration) / (z.Timestamp - a.Timestamp);
  console.log(`page main-thread busy: ${(busy * 100).toFixed(1)}% of one core; JS heap ${(z.JSHeapUsedSize / 1048576).toFixed(0)} MB`);
  await p.screenshot({ path: S + '24-all-view.png' });
  if (!process.env.NOCONTROL) {
    const id = await p.evaluate(() => [...window.doomwall.tiles.values()].find(t => t.online && !t.dead).id);
    await p.evaluate((id) => window.doomwall.takeControl(window.doomwall.tiles.get(id)), id); await sleep(3000);
    console.log('control', id, await p.evaluate(() => ({ viewer: !document.getElementById('viewer').classList.contains('hidden'), img: document.getElementById('vImg').src.slice(0, 5) })));
    await p.keyboard.press('Escape'); await sleep(3000);
    console.log('after Esc', JSON.stringify(await info()));
  }
  await b.close();
})();
