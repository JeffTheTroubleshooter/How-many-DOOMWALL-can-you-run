// Headless check: an already-open wall picks up newly added tiles without a page reload.
const puppeteer = require("puppeteer-core");
const URL_ = process.env.URL || "http://127.0.0.1:18080/";
const EXPECT_START = +(process.env.EXPECT_START || 300);
const EXPECT_END = +(process.env.EXPECT_END || 350);
const FLAG = process.env.FLAG_FILE || "/tmp/dw-addmore-go";
const SHOT = process.env.SHOT || "/tmp/dw-addmore-350.png";
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

(async () => {
  const b = await puppeteer.launch({
    executablePath: process.env.CHROME || "/usr/bin/google-chrome",
    headless: "new",
    args: ["--no-sandbox", "--disable-dev-shm-usage", "--window-size=1600,1000"],
    defaultViewport: { width: 1600, height: 1000 },
  });
  const p = await b.newPage();
  p.setDefaultTimeout(60000);
  await p.goto(URL_, { waitUntil: "networkidle2", timeout: 60000 });
  await p.waitForSelector(".tile");
  const info = () => p.evaluate(() => ({
    tiles: document.querySelectorAll(".tile").length,
    total: document.getElementById("totalCount") && document.getElementById("totalCount").textContent,
    alive: document.getElementById("onlineCount") && document.getElementById("onlineCount").textContent,
    off: document.getElementById("offCount") && document.getElementById("offCount").textContent,
  }));
  const start = await info();
  console.log("START", JSON.stringify(start));
  if (start.tiles !== EXPECT_START) {
    console.error("expected", EXPECT_START, "tiles at start, got", start.tiles);
    await b.close(); process.exit(1);
  }
  // tell the shell we have the page open; it will run add-more.sh, then touch FLAG
  const fs = require("fs");
  fs.writeFileSync(FLAG + ".ready", "ok\n");
  const t0 = Date.now();
  let end = start;
  while (Date.now() - t0 < 60000) {
    end = await info();
    if (end.tiles === EXPECT_END) break;
    await sleep(500);
  }
  console.log("END", JSON.stringify(end), "waited_ms", Date.now() - t0);
  await p.screenshot({ path: SHOT, fullPage: false });
  console.log("SHOT", SHOT);
  // never reloaded: history length stays 1 and URL is unchanged
  const meta = await p.evaluate(() => ({ href: location.href, hist: history.length }));
  console.log("PAGE", JSON.stringify(meta));
  await b.close();
  if (end.tiles !== EXPECT_END) {
    console.error("tiles did not reach", EXPECT_END, "without a reload");
    process.exit(1);
  }
})().catch((e) => { console.error(e); process.exit(1); });
