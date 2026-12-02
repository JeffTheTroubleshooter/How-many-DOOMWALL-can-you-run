// Screenshots of the live cluster resource bar (header) and its per-node panel.
const puppeteer = require('puppeteer-core');
const S = '/workspace/doom-wall/screens/';
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
(async () => {
  const b = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', headless: 'new',
    args: ['--no-sandbox', '--window-size=1920,1080'], defaultViewport: { width: 1920, height: 1080 } });
  const p = await b.newPage();
  p.on('console', m => console.log('console:', m.text()));
  await p.goto('http://localhost:8080/', { waitUntil: 'load' });
  await sleep(6000);
  await p.screenshot({ path: S + '18-cluster-bar.png' });
  await p.click('#cluster'); await sleep(2500);
  await p.screenshot({ path: S + '19-cluster-per-node.png' });
  await p.screenshot({ path: S + '20-header-closeup.png', clip: { x: 0, y: 0, width: 1920, height: 200 } });
  console.log(await p.$eval('#cluster', e => e.innerText.replace(/\s+/g, ' ')));
  const ov = await p.evaluate(() => { const h = document.querySelector('header'); return [h.scrollWidth, h.clientWidth]; });
  console.log('header scrollWidth/clientWidth', ov);
  await p.setViewport({ width: 1366, height: 768 }); await sleep(1500);
  console.log('1366 header', await p.evaluate(() => { const h = document.querySelector('header'); return [h.scrollWidth, h.clientWidth]; }));
  await p.screenshot({ path: S + '21-cluster-bar-1366.png', clip: { x: 0, y: 0, width: 1366, height: 120 } });
  await b.close();
})();
