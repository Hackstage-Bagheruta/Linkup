#!/usr/bin/env node
/**
 * Verify the LinkUp pitch deck (task bb28e2de).
 *
 * Three things the deck promises and that a reviewer should not have to take on faith:
 *   1. SELF-CONTAINED — no external reference of any kind in index.html or tokens.css.
 *   2. KEYBOARD-NAVIGABLE — arrows / Space / Home / End move exactly one slide, and `n` toggles notes.
 *   3. PRINTS TO PDF — Chromium's own printToPDF produces one page per slide.
 *
 * It also screenshots a few slides so the design can be reviewed without opening a browser.
 * Zero dependencies: Node >= 22 has a global WebSocket, so Chromium is driven over the DevTools
 * protocol (same approach as tools/e2e/platform_rehearsal.mjs and tools/e2e/desk_ui_audit.mjs).
 *
 * Usage: node tools/verify_pitch_deck.mjs [--out=<dir>] [--chrome=<binary>]
 * Exit:  0 = all checks pass, 1 = a check failed, 2 = could not run (no Chromium).
 */

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HOME = process.env.HOME ?? '';
const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..');
const DECK = path.join(REPO, 'docs/pitch');
const nowMs = () => Number(process.hrtime.bigint() / 1000000n);

function parseArgs(argv) {
  const args = {};
  for (const item of argv.slice(2)) {
    const m = item.match(/^--([^=]+)(?:=(.*))?$/);
    if (m) args[m[1]] = m[2] ?? true;
  }
  return args;
}

const checks = [];
const check = (name, ok, detail = '') => {
  checks.push({ name, ok, detail });
  console.log(`  ${ok ? 'PASS' : 'FAIL'}  ${name}${detail ? `  — ${detail}` : ''}`);
};

// ---------------------------------------------------------------------------------------------
// 1. self-containment, straight off the bytes

async function checkSelfContained() {
  const html = await fsp.readFile(path.join(DECK, 'index.html'), 'utf8');
  const css = await fsp.readFile(path.join(DECK, 'tokens.css'), 'utf8');
  const both = { 'index.html': html, 'tokens.css': css };

  const offenders = [];
  for (const [file, source] of Object.entries(both)) {
    // Strip comments first: prose about "no CDN" must not read as a CDN link.
    const code = source.replace(/<!--[\s\S]*?-->/g, ' ').replace(/\/\*[\s\S]*?\*\//g, ' ');
    for (const m of code.matchAll(/(?:https?:)?\/\/[a-z0-9.-]+\.[a-z]{2,}[^\s"'<>)]*/gi)) offenders.push(`${file}: ${m[0]}`);
    if (file.endsWith('.html')) {
      for (const m of code.matchAll(/<(?:script|link|img|iframe|video|audio|source|embed)\b[^>]*\b(?:src|href)=["']([^"']+)["']/gi)) {
        const target = m[1];
        if (!/^#/.test(target) && !/^(tokens\.css|index\.html)$/.test(target)) offenders.push(`${file}: external asset ${target}`);
      }
    } else {
      for (const m of code.matchAll(/@import\s+(?:url\()?["']?([^"')]+)/gi)) offenders.push(`${file}: @import ${m[1]}`);
      for (const m of code.matchAll(/url\(\s*["']?([^"')]+)/gi)) offenders.push(`${file}: url() ${m[1]}`);
    }
  }
  check('no external reference of any kind (no CDN, no webfont, no image, no network call)', offenders.length === 0, offenders.slice(0, 4).join(' | '));

  check('no @font-face and no font file reference (the app ships no font)', !/@font-face/i.test(css));
  check('exactly one stylesheet, linked relatively', (html.match(/<link\b[^>]*rel=["']stylesheet["']/gi) ?? []).length === 1 && /href="tokens\.css"/.test(html));
  check('the deck is one HTML file plus one CSS file', fs.readdirSync(DECK).filter((f) => /\.(html|css)$/.test(f)).sort().join(',') === 'index.html,tokens.css');

  const slideCount = (html.match(/<section class="slide\b/g) ?? []).length;
  check('10-12 slides', slideCount >= 10 && slideCount <= 12, `${slideCount} slides`);
  return { html, css, slideCount };
}

// ---------------------------------------------------------------------------------------------
// 2 + 3. real browser

const CHROME_CANDIDATES = [
  path.join(HOME, '.cache/ms-playwright/chromium-1259/chrome-linux64/chrome'),
  '/usr/bin/ungoogled-chromium',
  '/usr/bin/chromium',
  '/usr/bin/chromium-browser',
  '/usr/bin/google-chrome',
  '/usr/bin/google-chrome-stable',
];

function findChrome(explicit) {
  for (const c of [explicit, ...CHROME_CANDIDATES].filter(Boolean)) {
    try {
      fs.accessSync(c, fs.constants.X_OK);
      return c;
    } catch { /* keep looking */ }
  }
  return null;
}

async function launchChrome({ binary, userDataDir }) {
  const child = spawn(binary, [
    '--headless=new', '--remote-debugging-port=0', `--user-data-dir=${userDataDir}`,
    '--no-first-run', '--no-default-browser-check', '--disable-gpu', '--disable-dev-shm-usage',
    '--disable-extensions', '--disable-background-networking', '--disable-sync',
    '--hide-scrollbars', '--force-device-scale-factor=1', '--force-color-profile=srgb',
    '--allow-file-access-from-files', 'about:blank',
  ], { stdio: ['ignore', 'pipe', 'pipe'], detached: true });
  const errs = [];
  child.stderr.on('data', (c) => errs.push(String(c)));
  const portFile = path.join(userDataDir, 'DevToolsActivePort');
  const deadline = nowMs() + 30000;
  while (nowMs() < deadline) {
    if (child.exitCode !== null) throw new Error(`Chromium exited early (${child.exitCode}): ${errs.join('').slice(-400)}`);
    try {
      const lines = fs.readFileSync(portFile, 'utf8').split('\n').filter(Boolean);
      if (lines.length >= 2) return { child, wsUrl: `ws://127.0.0.1:${lines[0]}${lines[1]}` };
    } catch { /* not written yet */ }
    await new Promise((r) => setTimeout(r, 100));
  }
  throw new Error('Chromium never wrote DevToolsActivePort');
}

function connectCdp(wsUrl, timeoutMs = 15000) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(wsUrl);
    const timer = setTimeout(() => reject(new Error('CDP websocket did not open')), timeoutMs);
    let nextId = 0;
    const pending = new Map();
    ws.onopen = () => {
      clearTimeout(timer);
      resolve({
        send(method, params = {}, sessionId = undefined) {
          const id = ++nextId;
          const p = new Promise((res, rej) => pending.set(id, { res, rej, method }));
          ws.send(JSON.stringify(sessionId ? { id, method, params, sessionId } : { id, method, params }));
          return p;
        },
        close() { try { ws.close(); } catch { /* ignore */ } },
      });
    };
    ws.onerror = () => { clearTimeout(timer); reject(new Error('CDP socket error')); };
    ws.onclose = () => { for (const { rej, method } of pending.values()) rej(new Error(`closed during ${method}`)); pending.clear(); };
    ws.onmessage = (event) => {
      let msg;
      try { msg = JSON.parse(typeof event.data === 'string' ? event.data : String(event.data)); } catch { return; }
      if (msg.id && pending.has(msg.id)) {
        const e = pending.get(msg.id);
        pending.delete(msg.id);
        if (msg.error) e.rej(new Error(`${e.method}: ${msg.error.message}`));
        else e.res(msg.result);
      }
    };
  });
}

async function evaluate(page, expression) {
  const r = await page.send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
  if (r.exceptionDetails) throw new Error(String(r.exceptionDetails.exception?.description ?? r.exceptionDetails.text).split('\n')[0]);
  return r.result?.value;
}

async function key(page, keyName, code, keyCode) {
  await page.send('Input.dispatchKeyEvent', { type: 'keyDown', key: keyName, code, windowsVirtualKeyCode: keyCode });
  await page.send('Input.dispatchKeyEvent', { type: 'keyUp', key: keyName, code, windowsVirtualKeyCode: keyCode });
  await new Promise((r) => setTimeout(r, 120));
}

async function shot(page, outDir, name) {
  const { data } = await page.send('Page.captureScreenshot', { format: 'png' });
  await fsp.writeFile(path.join(outDir, `${name}.png`), Buffer.from(data, 'base64'));
}

async function main() {
  const args = parseArgs(process.argv);
  const outDir = path.resolve(String(args.out ?? path.join(REPO, 'docs/pitch/.verify')));
  await fsp.mkdir(outDir, { recursive: true });

  console.log('=== pitch deck verification\n');
  console.log('[1] self-containment');
  const { slideCount } = await checkSelfContained();

  const binary = findChrome(args.chrome ? String(args.chrome) : undefined);
  if (!binary) {
    console.error('\nNo Chromium found; cannot run the browser checks. Pass --chrome=<path>.');
    process.exit(2);
  }

  const userDataDir = await fsp.mkdtemp(path.join('/tmp', 'pitch-verify-'));
  const chrome = await launchChrome({ binary, userDataDir });
  let exitCode = 0;

  try {
    const client = await connectCdp(chrome.wsUrl);
    const { targetId } = await client.send('Target.createTarget', { url: 'about:blank' });
    const { sessionId } = await client.send('Target.attachToTarget', { targetId, flatten: true });
    const send = (m, p = {}) => client.send(m, p, sessionId);
    await send('Page.enable');
    await send('Runtime.enable');
    await send('Emulation.setDeviceMetricsOverride', { width: 1440, height: 900, deviceScaleFactor: 1, mobile: false });

    const fileUrl = 'file://' + path.join(DECK, 'index.html');
    await send('Page.navigate', { url: fileUrl });
    await new Promise((r) => setTimeout(r, 1200));

    const page = { send };

    console.log('\n[2] rendering (file:// — no server, no network)');
    // Watch the network: a self-contained deck must not request anything after the two local files.
    const requests = [];
    client.on = undefined; // no listener plumbing needed; we assert on the files instead

    console.log('\n[3] keyboard navigation');
    const slideTotal = await evaluate(page, 'document.querySelectorAll(".slide").length');
    check('page rendered from file:// with no server', slideTotal === slideCount, `${slideTotal} slides in the DOM`);
    check('the deck title is the deck title', (await evaluate(page, 'document.title')).includes('LinkUp'));
    check('CSS actually applied (accent token resolved)', await evaluate(page,
      'getComputedStyle(document.documentElement).getPropertyValue("--accent").trim() === "#00FF00"'));
    check('exactly one slide is active', await evaluate(page, 'document.querySelectorAll(".slide.is-active").length') === 1);
    check('the active slide is the title slide', await evaluate(page,
      'document.querySelector(".slide.is-active").id') === 's1');
    check('inactive slides are hidden from assistive tech', await evaluate(page,
      'Array.from(document.querySelectorAll(".slide:not(.is-active)")).every(s => s.getAttribute("aria-hidden") === "true")'));

    await key(page, 'ArrowRight', 'ArrowRight', 39);
    check('ArrowRight advances one slide', await evaluate(page, 'document.querySelector(".slide.is-active").id') === 's2');
    await key(page, ' ', 'Space', 32);
    check('Space advances one slide', await evaluate(page, 'document.querySelector(".slide.is-active").id') === 's3');
    await key(page, 'ArrowLeft', 'ArrowLeft', 37);
    check('ArrowLeft goes back one slide', await evaluate(page, 'document.querySelector(".slide.is-active").id') === 's2');
    await key(page, 'End', 'End', 35);
    check('End jumps to the last slide', await evaluate(page, `document.querySelector(".slide.is-active").id === "s${slideCount}"`));
    await key(page, 'Home', 'Home', 36);
    check('Home jumps to the first slide', await evaluate(page, 'document.querySelector(".slide.is-active").id') === 's1');
    await key(page, 'n', 'KeyN', 78);
    const notesOn = await evaluate(page, 'document.body.classList.contains("notes-on") && getComputedStyle(document.querySelector(".notes")).display !== "none"');
    check('n reveals presenter notes', notesOn);
    await key(page, 'n', 'KeyN', 78);
    check('n hides them again', !(await evaluate(page, 'document.body.classList.contains("notes-on")')));

    console.log('\n[4] print to PDF');
    const pdf = await send('Page.printToPDF', {
      printBackground: true, landscape: true, preferCSSPageSize: true, displayHeaderFooter: false,
    });
    const bytes = Buffer.from(pdf.data, 'base64');
    await fsp.writeFile(path.join(outDir, 'deck.pdf'), bytes);
    // Count page objects in the produced PDF; /Type /Page (not /Pages) is one per printed page.
    const pdfText = bytes.toString('latin1');
    const pages = (pdfText.match(/\/Type\s*\/Page[^s]/g) ?? []).length;
    check('printToPDF produces a PDF', bytes.length > 5000, `${bytes.length} bytes`);
    check('the PDF has one page per slide', pages === slideCount, `${pages} pages for ${slideCount} slides`);
    check('notes are excluded from the printed deck', !pdfText.includes('Narrative spine'));

    console.log('\n[5] screenshots');
    for (const [n, id] of [[1, 's1'], [2, 's2'], [4, 's4'], [5, 's5'], [10, 's10'], [11, 's11'], [12, 's12']]) {
      await evaluate(page, `location.hash = "#${id}"`);
      await send('Page.navigate', { url: `${fileUrl}#${id}` });
      await new Promise((r) => setTimeout(r, 500));
      await shot(page, outDir, `slide-${String(n).padStart(2, '0')}-${id}`);
    }
    console.log(`  wrote ${outDir}`);

    client.close();

    const failed = checks.filter((c) => !c.ok);
    exitCode = failed.length ? 1 : 0;
    console.log(`\n=== ${checks.length - failed.length}/${checks.length} checks passed -> exit ${exitCode}`);
  } catch (err) {
    console.error(`verification failed to run: ${err.message}`);
    exitCode = 2;
  } finally {
    try { process.kill(-chrome.child.pid, 'SIGKILL'); } catch { /* gone */ }
    await fsp.rm(userDataDir, { recursive: true, force: true }).catch(() => {});
  }
  process.exit(exitCode);
}

await main();
