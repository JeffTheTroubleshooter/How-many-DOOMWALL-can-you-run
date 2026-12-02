// Paged wall: header counts cover every container, page buttons switch the 100 (here: per_page) visible tiles.
const puppeteer = require('puppeteer-core');
const S = '/workspace/doom-wall/screens/';
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const PER = +(process.env.PER || 50);
(async () => {
  const b = await puppeteer.launch({ executablePath: '/usr/bin/google-chrome', headless: 'new',
    args: ['--no-sandbox', '--window-size=1920,1080'], defaultViewport: { width: 1920, height: 1080 } });
  const p = await b.newPage();
  await p.goto(`http://localhost:8080/?per_page=${PER}`, { waitUntil: 'load' });
  await sleep(9000);
  const info = () => p.evaluate(() => ({ tiles: document.querySelectorAll('.tile').length, live: document.querySelectorAll('.tile:not(.offline)').length,
    first: document.querySelector('.tile .id').textContent, alive: document.getElementById('onlineCount').textContent,
    total: document.getElementById('totalCount').textContent, pager: document.getElementById('pager').innerText.replace(/\s+/g, ' ') }));
  console.log('page 1', await info());
  await p.screenshot({ path: S + '22-paged-wall-page1.png' });
  await p.click('#pager button[data-p="3"]'); await sleep(7000);
  console.log('page 3', await info(), p.url());
  await p.screenshot({ path: S + '23-paged-wall-page3.png' });
  await p.keyboard.press('PageUp'); await sleep(5000);
  console.log('after PageUp', await info());
  await b.close();
})();
