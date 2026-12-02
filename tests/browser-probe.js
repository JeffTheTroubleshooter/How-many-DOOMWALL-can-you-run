// usage: EXE=/usr/bin/brave-browser node browser-probe.js http://HOST:8080/?page=all out.png   (Chromium family, throwaway profile)
// probe: open ?page=all in a Chromium-family browser (throwaway profile); log console/page errors, ws events, tile counts, moving frames
const puppeteer = require('puppeteer-core'), fs = require('fs'), os = require('os');
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const URL_ = process.argv[2], OUT = process.argv[3] || '', EXE = process.env.EXE || '/usr/bin/brave-browser';
const prof = fs.mkdtempSync(os.tmpdir() + '/dwprof-');
function tree(root){const kids={};for(const d of fs.readdirSync('/proc')){if(!/^\d+$/.test(d))continue;try{const st=fs.readFileSync(`/proc/${d}/stat`,'utf8');const pp=+st.slice(st.lastIndexOf(')')+2).split(' ')[1];(kids[pp]=kids[pp]||[]).push(+d);}catch(_){}}const out=[],q=[root];while(q.length){const p=q.pop();out.push(p);q.push(...(kids[p]||[]));}return out;}
function ticks(ps){let s=0;for(const p of ps){try{const f=fs.readFileSync(`/proc/${p}/stat`,'utf8').split(') ')[1].split(' ');s+=+f[11]+ +f[12];}catch(_){}}return s;}
(async()=>{
  const b = await puppeteer.launch({executablePath:EXE, headless:'new', userDataDir:prof, defaultViewport:{width:1920,height:1080},
    args:['--no-sandbox','--window-size=1920,1080','--no-first-run','--disable-extensions']});
  try{
  const p = await b.newPage();
  p.on('console', m=>console.log('console:', m.type(), m.text().slice(0,200)));
  p.on('pageerror', e=>console.log('PAGEERROR:', e.message));
  p.on('requestfailed', r=>console.log('REQFAILED:', r.url().slice(0,100), r.failure()&&r.failure().errorText));
  const cdp = await p.target().createCDPSession(); await cdp.send('Network.enable');
  cdp.on('Network.webSocketCreated', e=>console.log('WS created', e.url));
  cdp.on('Network.webSocketClosed', e=>console.log('WS closed'));
  cdp.on('Network.webSocketHandshakeResponseReceived', e=>console.log('WS handshake', e.response.status));
  await p.goto(URL_, {waitUntil:'load'});
  await sleep(+(process.env.WARM||20000));
  const info = ()=>p.evaluate(()=>({tiles:document.querySelectorAll('.tile').length, live:document.querySelectorAll('.tile:not(.offline)').length, dead:document.querySelectorAll('.tile.dead').length,
    alive:document.getElementById('onlineCount').textContent, total:document.getElementById('totalCount').textContent, clock:document.getElementById('clockTime').textContent}));
  console.log('info', JSON.stringify(await info()));
  const moving = await p.evaluate(async()=>{const ts=[...document.querySelectorAll('.tile')];const n=new Map(ts.map(t=>[t,0]));
    const ob=new MutationObserver(ms=>ms.forEach(m=>{const t=m.target.closest('.tile');if(t)n.set(t,n.get(t)+1);}));ts.forEach(t=>ob.observe(t.querySelector('img'),{attributes:true,attributeFilter:['src']}));
    await new Promise(r=>setTimeout(r,6000));ob.disconnect();return {tilesWithFrames:[...n.values()].filter(v=>v>=2).length, total:ts.length};});
  console.log('moving frames', JSON.stringify(moving));
  const ps=tree(b.process().pid), t0=ticks(ps), w0=Date.now(); await sleep(10000);
  console.log('browser CPU %% of one core:', (100*(ticks(tree(b.process().pid))-t0)/100/((Date.now()-w0)/1000)).toFixed(0));
  if(OUT) await p.screenshot({path:OUT});
  } finally { await b.close(); fs.rmSync(prof,{recursive:true,force:true}); }
})();
