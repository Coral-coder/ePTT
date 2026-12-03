// Renders the App Store screenshots: node render.mjs [filter] (from this folder).
// Needs Node and Playwright (a global install, or one found through NODE_PATH). If sharp is
// available (also through NODE_PATH) the PNGs are flattened to RGB, as App Store Connect wants
// screenshots without an alpha channel; otherwise they are written as Playwright makes them.
import { createRequire } from 'module';
import { execSync } from 'child_process';
import path from 'path';
import fs from 'fs';
const require = createRequire(import.meta.url);
function load(name) {
  try { return require(name); } catch {}
  try { return require(path.join(execSync('npm root -g').toString().trim(), name)); } catch {}
  return null;
}
const playwright = load('playwright');
if (!playwright) { console.error('Playwright not found: npm install -g playwright, or set NODE_PATH.'); process.exit(1); }
const sharp = load('sharp');
if (!sharp) console.warn('sharp not found: PNGs keep their alpha channel (flatten them before uploading).');

const here = path.dirname(new URL(import.meta.url).pathname);
const out = path.join(here, '..');
const qr = 'data:image/svg+xml;base64,' + fs.readFileSync(path.join(here, 'qr.svg')).toString('base64');
const phone = ['talk', 'rx', 'tx', 'channels', 'invite', 'orbit'];
const jobs = [
  // iPhone 6.9" (1320 × 2868)
  ...phone.map((s, i) => ({ device: 'iphone', screen: s, w: 440, h: 956, scale: 3, file: `iphone-6.9/${i + 1}-${s}.png` })),
  // iPhone 6.3" (1206 × 2622)
  ...phone.map((s, i) => ({ device: 'iphone63', screen: s, w: 402, h: 874, scale: 3, file: `iphone-6.3/${i + 1}-${s}.png` })),
  // iPad 13" (2064 × 2752)
  ...['talk', 'rx', 'channels', 'invite', 'orbit'].map((s, i) => ({ device: 'ipad', screen: s, w: 1032, h: 1376, scale: 2, file: `ipad-13/${i + 1}-${s}.png` })),
  // Apple Watch 46 mm (416 × 496)
  ...['watch-idle', 'watch-rx'].map((s, i) => ({ device: 'watch', screen: s, w: 208, h: 248, scale: 2, file: `watch/${i + 1}-${s.replace('watch-', '')}.png` })),
];
const only = process.argv[2];
const browser = await playwright.chromium.launch();
for (const job of jobs.filter(j => !only || j.file.includes(only))) {
  const page = await browser.newPage({ viewport: { width: job.w, height: job.h }, deviceScaleFactor: job.scale });
  const url = `file://${path.join(here, 'screens.html')}?device=${job.device}&screen=${job.screen}&qr=${encodeURIComponent(qr)}`;
  await page.goto(url);
  await page.waitForSelector('body[data-ready="1"]');
  await page.waitForTimeout(150);
  const file = path.join(out, job.file);
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const png = await page.screenshot({ clip: { x: 0, y: 0, width: job.w, height: job.h } });
  if (sharp) await sharp(png).flatten({ background: '#01040A' }).removeAlpha().png({ compressionLevel: 9 }).toFile(file);
  else fs.writeFileSync(file, png);
  console.log(job.file);
  await page.close();
}
await browser.close();
