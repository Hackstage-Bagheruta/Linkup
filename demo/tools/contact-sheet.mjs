#!/usr/bin/env node
// Builds demo/contact-sheet.png from the stills the renderer produced, laid out with the same
// typography as the cuts. Deterministic: the grid, the labels and the size are fixed here.

import { writeFileSync, readFileSync, existsSync, rmSync, mkdirSync, statSync } from 'node:fs';
import { dirname, join, resolve, basename } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { openPage } from './cdp.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const DEMO = resolve(HERE, '..');
const CUTS = JSON.parse(readFileSync(join(DEMO, 'shots', 'cuts.json'), 'utf8'));
const stillsDir = join(DEMO, 'out', 'stills');

const WIDTH = 3840;
const HEIGHT = 2160;

const LABELS = {
  hero: 'Hero · 30 s · 1080x1920',
  teaser: 'Teaser · 10 s · 1080x1080',
  walkthrough: 'Walkthrough · 4 m 48 s · 1920x1080',
};
const HEIGHTS = { hero: 560, teaser: 300, walkthrough: 262 };

// A readable spread of each cut, not every still.
const PICK = {
  hero: [1.4, 7.6, 14.8, 21.0, 23.4, 27.8],
  teaser: [2.0, 3.3, 6.2, 8.6],
  walkthrough: [26.0, 60.0, 102.0, 132.0, 160.0, 190.0, 238.0, 262.0],
};

const secs = [];
for (const cut of CUTS.cuts) {
  const frames = (PICK[cut.id] ?? cut.stills ?? [])
    .map((t) => {
      const name = `${cut.id}-${t.toFixed(2).replace('.', '_')}.png`;
      const path = join(stillsDir, name);
      return existsSync(path) ? { src: pathToFileURL(path).href, label: `${cut.id} · ${t.toFixed(1)}s` } : null;
    })
    .filter(Boolean);
  if (frames.length) secs.push({ label: LABELS[cut.id] ?? cut.id, height: HEIGHTS[cut.id] ?? 260, frames });
}

if (!secs.length) {
  console.error('no stills found — run `make -C demo stills` first');
  process.exit(1);
}

const data = {
  sections: secs,
  meta: [
    'LinkUp — DEMO-1',
    'every frame rendered from demo/scenes',
    'contact sheet built by the pipeline',
  ],
  foot: [
    'make -C demo all · make -C demo sheet',
    `${secs.reduce((n, s) => n + s.frames.length, 0)} frames shown`,
  ],
};

const dataPath = join(DEMO, 'scenes', 'contact-data.js');
writeFileSync(dataPath, `window.CONTACT = ${JSON.stringify(data)};\n`);

const chromes = [
  process.env.LINKUP_CHROMIUM,
  `${process.env.HOME}/.cache/ms-playwright/chromium-1259/chrome-linux64/chrome`,
].filter(Boolean);
const chromePath = chromes.find((p) => existsSync(p));
if (!chromePath) { console.error('Chromium not found; set LINKUP_CHROMIUM'); process.exit(2); }

const page = await openPage({
  chromePath,
  url: pathToFileURL(join(DEMO, 'scenes', 'contact-sheet.html')).href,
  width: WIDTH,
  height: HEIGHT,
});
// shrink to the sheet's real height so there is no dead black band at the bottom
const contentH = await page.evaluate("Math.ceil(document.getElementById('sheet').getBoundingClientRect().height)");
const finalH = Math.min(HEIGHT, Math.max(800, Number(contentH) || HEIGHT));
await page.setViewport(WIDTH, finalH);
const png = await page.screenshot('png');
await page.close();
rmSync(dataPath, { force: true });

const outPath = join(DEMO, 'contact-sheet.png');
mkdirSync(dirname(outPath), { recursive: true });
writeFileSync(outPath, png);
console.log(`contact-sheet.png  ${WIDTH}x${finalH}  ${statSync(outPath).size} bytes  ${secs.length} sections`);
