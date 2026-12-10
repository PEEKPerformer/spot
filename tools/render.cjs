// Draw docs/index.html frame by frame into PNGs, for the animated picture in the README.
//
//   NODE_PATH=$(npm root -g) node tools/render.cjs <frames folder> <output folder> <fps> <width>
//
// The page shows a recording of Spot with the remote drawn beside it. Here the recording
// is fed in as numbered JPEG frames, so every picture matches its moment exactly.
const { chromium } = require("playwright");
const http = require("http");
const fs = require("fs");
const path = require("path");

const [frames, out, fpsArg, widthArg] = process.argv.slice(2);
const fps = Number(fpsArg || 15), width = Number(widthArg || 960);
const docs = path.join(__dirname, "..", "docs");
const types = { ".html": "text/html", ".js": "text/javascript", ".json": "application/json", ".jpg": "image/jpeg", ".mp4": "video/mp4" };

const server = http.createServer((req, res) => {
  const url = decodeURIComponent(req.url.split("?")[0]);
  const file = url.startsWith("/frames/") ? path.join(frames, url.slice(8)) : path.join(docs, url === "/" ? "index.html" : url);
  fs.readFile(file, (err, data) => {
    if (err) { res.writeHead(404); res.end(); return; }
    res.writeHead(200, { "Content-Type": types[path.extname(file)] || "application/octet-stream" });
    res.end(data);
  });
});

(async () => {
  await new Promise(r => server.listen(0, "127.0.0.1", r));
  const count = fs.readdirSync(frames).filter(f => f.endsWith(".jpg")).length;
  // The Chrome that is installed, so no browser has to be downloaded for this.
  const browser = await chromium.launch({ channel: "chrome" });
  const page = await browser.newPage({ viewport: { width, height: Math.round(width * 0.8) }, deviceScaleFactor: 1 });
  page.on("pageerror", e => { console.error(String(e)); process.exit(1); });
  await page.goto(`http://127.0.0.1:${server.address().port}/?render=1`);
  await page.waitForFunction("window.ready === true");
  const stage = await page.$("#stage");
  fs.mkdirSync(out, { recursive: true });
  for (let i = 0; i < count; i++) {
    await page.evaluate(([i, fps]) => window.renderFrame(i, fps), [i, fps]);
    await stage.screenshot({ path: path.join(out, String(i + 1).padStart(5, "0") + ".png") });
  }
  await browser.close();
  server.close();
  console.log(`drew ${count} frames`);
})();
