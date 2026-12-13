#!/usr/bin/env node
/**
 * DEMO-1 deterministic renderer.
 *
 * One headless Chrome session (CDP) renders each story frame by evaluating window.setFrame(t),
 * then ffmpeg encodes the PNG sequence. No Math.random/Date.now in the scenes; the capture is
 * frame-exact and reproducible.
 *
 * Usage:
 *   node demo/render.mjs --all
 *   node demo/render.mjs --cut hero
 *   node demo/render.mjs --determinism
 */
import fs from 'node:fs';
import path from 'node:path';
import { spawn, execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import crypto from 'node:crypto';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const DEMO = __dirname;
const OUT = path.join(DEMO, 'out');
const SCENE = path.join(DEMO, 'scenes/story.html');

const CUTS = {
  hero: { width: 1080, height: 1920, duration: 30, fps: 30 },
  teaser: { width: 1080, height: 1080, duration: 10, fps: 30 },
  walkthrough: { width: 1920, height: 1080, duration: 180, fps: 15 },
};

function whichChrome() {
  const candidates = [
    process.env.CHROME_BIN,
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    path.join(process.env.HOME || '', '.cache/ms-playwright/chromium-1259/chrome-mac/Chromium.app/Contents/MacOS/Chromium'),
    path.join(process.env.HOME || '', 'Library/Caches/ms-playwright/chromium-1259/chrome-mac/Chromium.app/Contents/MacOS/Chromium'),
  ].filter(Boolean);
  for (const candidate of candidates) if (fs.existsSync(candidate)) return candidate;
  throw new Error('No Chrome/Chromium found; set CHROME_BIN');
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

class CDP {
  constructor(ws) {
    this.ws = ws;
    this.id = 0;
    this.pending = new Map();
    ws.onmessage = (event) => {
      const msg = JSON.parse(event.data);
      if (msg.id && this.pending.has(msg.id)) {
        const { resolve, reject } = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        if (msg.error) reject(new Error(msg.error.message));
        else resolve(msg.result);
      }
    };
  }
  send(method, params = {}, sessionId) {
    const id = ++this.id;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.ws.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
    });
  }
}

async function connect(port) {
  for (let i = 0; i < 100; i += 1) {
    try {
      const version = await (await fetch(`http://127.0.0.1:${port}/json/version`)).json();
      const ws = new WebSocket(version.webSocketDebuggerUrl);
      await new Promise((resolve, reject) => {
        ws.onopen = resolve;
        ws.onerror = reject;
      });
      return new CDP(ws);
    } catch {
      await sleep(100);
    }
  }
  throw new Error('Chrome DevTools endpoint did not start');
}

async function launch(width, height) {
  const chrome = whichChrome();
  const userDir = fs.mkdtempSync(path.join(process.env.TMPDIR || '/tmp', 'linkup-demo-chrome-'));
  const port = 9300 + (process.pid % 500);
  const child = spawn(chrome, [
    '--headless=new',
    `--remote-debugging-port=${port}`,
    `--user-data-dir=${userDir}`,
    `--window-size=${width},${height}`,
    '--hide-scrollbars',
    '--allow-file-access-from-files',
    '--no-first-run',
    '--no-default-browser-check',
    '--disable-sync',
    '--disable-background-networking',
    'about:blank',
  ], { stdio: 'ignore' });
  const cdp = await connect(port);
  const { targetId } = await cdp.send('Target.createTarget', { url: 'about:blank' });
  const { sessionId } = await cdp.send('Target.attachToTarget', { targetId, flatten: true });
  await cdp.send('Page.enable', {}, sessionId);
  await cdp.send('Runtime.enable', {}, sessionId);
  await cdp.send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile: false }, sessionId);
  return { cdp, child, sessionId, userDir };
}

async function renderFrames(cut, opts = {}) {
  const spec = CUTS[cut];
  const width = opts.width || spec.width;
  const height = opts.height || spec.height;
  const duration = opts.duration || spec.duration;
  const fps = opts.fps || spec.fps;
  const frameDir = opts.frameDir || path.join(OUT, 'frames', cut);
  fs.rmSync(frameDir, { recursive: true, force: true });
  fs.mkdirSync(frameDir, { recursive: true });

  const { cdp, child, sessionId, userDir } = await launch(width, height);
  const count = Math.round(duration * fps);
  try {
    await cdp.send('Page.navigate', { url: `file://${SCENE}?cut=${cut}` }, sessionId);
    for (let i = 0; i < 100; i += 1) {
      const { result } = await cdp.send('Runtime.evaluate', { expression: 'document.readyState', returnByValue: true }, sessionId);
      if (result.value === 'complete') break;
      await sleep(50);
    }
    await cdp.send('Runtime.evaluate', { expression: 'typeof window.DEMO_DATA', returnByValue: true }, sessionId);
    for (let i = 0; i < count; i += 1) {
      const t = i / fps;
      await cdp.send('Runtime.evaluate', { expression: `window.setFrame(${t})`, returnByValue: true }, sessionId);
      const shot = await cdp.send('Page.captureScreenshot', { format: 'png', captureBeyondViewport: false }, sessionId);
      const file = path.join(frameDir, `${String(i + 1).padStart(5, '0')}.png`);
      fs.writeFileSync(file, Buffer.from(shot.data, 'base64'));
      if (i % 60 === 0) process.stdout.write(`  ${cut} ${i + 1}/${count}\r`);
    }
    process.stdout.write(`  ${cut} ${count}/${count}\n`);
  } finally {
    try { child.kill('SIGKILL'); } catch {}
    await sleep(150);
    try { fs.rmSync(userDir, { recursive: true, force: true, maxRetries: 3, retryDelay: 100 }); } catch {}
  }
  return { frameDir, count, fps, width, height, duration };
}

function ffmpeg(args) {
  execFileSync('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', ...args], { stdio: 'inherit' });
}

function encode(cut, info, out = path.join(OUT, `${cut}.mp4`)) {
  ffmpeg([
    '-framerate', String(info.fps),
    '-i', path.join(info.frameDir, '%05d.png'),
    '-c:v', 'libx264',
    '-preset', 'medium',
    '-crf', cut === 'walkthrough' ? '20' : '18',
    '-pix_fmt', 'yuv420p',
    '-r', '30',
    '-movflags', '+faststart',
    '-fflags', '+bitexact',
    '-flags:v', '+bitexact',
    '-map_metadata', '-1',
    out,
  ]);
  return out;
}

function sha256(file) {
  return crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
}

function contactSheet(heroFile) {
  const out = path.join(OUT, 'contact-sheet.png');
  ffmpeg(['-i', heroFile, '-vf', "select='not(mod(n,90))',scale=270:-1,tile=5x2", '-frames:v', '1', out]);
  return out;
}

function writeSrt() {
  const cues = [
    [0, 14, 'The problem: a crowded festival with no usable network.'],
    [14, 42, 'Radar: distance, a point and an honest uncertainty halo.'],
    [42, 75, 'Messaging: A sends, B relays, C receives — all offline.'],
    [75, 115, 'Bundled venue map and signed crowd levels.'],
    [115, 155, 'Organizer desk: reports, status actions, signed announcements.'],
    [155, 180, 'Privacy first: no accounts, opt-in only. LinkUp.'],
  ];
  const ts = (s) => {
    const h = String(Math.floor(s / 3600)).padStart(2, '0');
    const m = String(Math.floor((s % 3600) / 60)).padStart(2, '0');
    const sec = String(s % 60).padStart(2, '0');
    return `${h}:${m}:${sec},000`;
  };
  const text = cues.map(([from, to, line], i) => `${i + 1}\n${ts(from)} --> ${ts(to)}\n${line}\n`).join('\n');
  const file = path.join(OUT, 'walkthrough.srt');
  fs.writeFileSync(file, text);
  return file;
}

async function all() {
  fs.mkdirSync(OUT, { recursive: true });
  execFileSync(process.execPath, [path.join(DEMO, 'prepare.mjs')], { stdio: 'inherit' });
  const manifest = { generated_by: 'demo/render.mjs', cuts: {} };
  for (const cut of Object.keys(CUTS)) {
    const info = await renderFrames(cut);
    const file = encode(cut, info);
    manifest.cuts[cut] = {
      file: path.relative(ROOT, file),
      bytes: fs.statSync(file).size,
      sha256: sha256(file),
      width: info.width,
      height: info.height,
      seconds: info.duration,
      source_fps: info.fps,
    };
    console.log(`${cut}: ${manifest.cuts[cut].bytes} B ${manifest.cuts[cut].sha256.slice(0, 16)}…`);
  }
  const hero = path.join(OUT, 'hero.mp4');
  manifest.contact_sheet = path.relative(ROOT, contactSheet(hero));
  manifest.srt = path.relative(ROOT, writeSrt());
  fs.writeFileSync(path.join(OUT, 'manifest.json'), `${JSON.stringify(manifest, null, 2)}\n`);
  console.log('wrote demo/out/manifest.json');
}

async function determinism() {
  fs.mkdirSync(OUT, { recursive: true });
  const labels = ['a', 'b'];
  const frameHashes = [];
  const videoHashes = [];
  for (const label of labels) {
    const dir = path.join(OUT, `determinism-${label}`);
    const info = await renderFrames('teaser', { frameDir: dir });
    const files = fs.readdirSync(dir).sort();
    const hash = crypto.createHash('sha256');
    for (const file of files) hash.update(fs.readFileSync(path.join(dir, file)));
    frameHashes.push(hash.digest('hex'));
    const video = path.join(OUT, `determinism-${label}.mp4`);
    encode('teaser', info, video);
    videoHashes.push(sha256(video));
    console.log(`${label}: frames ${frameHashes.at(-1)} · mp4 ${videoHashes.at(-1)}`);
  }
  if (frameHashes[0] !== frameHashes[1]) throw new Error('determinism failure: frame sequences differ');
  if (videoHashes[0] !== videoHashes[1]) throw new Error('determinism failure: encoded teaser differs');
  console.log('determinism OK: teaser frame sequence and MP4 are identical');
}

async function main() {
  const args = process.argv.slice(2);
  if (args.includes('--all')) return all();
  if (args.includes('--determinism')) return determinism();
  const cutIndex = args.indexOf('--cut');
  if (cutIndex >= 0) {
    const cut = args[cutIndex + 1];
    if (!CUTS[cut]) throw new Error(`unknown cut ${cut}`);
    const info = await renderFrames(cut);
    const file = encode(cut, info);
    console.log(`${cut}: ${file}`);
    return;
  }
  console.log('usage: node demo/render.mjs --all | --cut <hero|teaser|walkthrough> | --determinism');
}

main().catch((err) => { console.error(err); process.exit(1); });
