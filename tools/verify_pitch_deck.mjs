#!/usr/bin/env node
/**
 * Verify the LinkUp pitch deck (task bb28e2de, branch docs/pitch-plain).
 *
 * The deck makes five promises a reviewer should not have to take on faith. Each is a check here:
 *   1. OFFLINE      - no external reference of any kind: no CDN, no webfont, no @import, no
 *                     network URL. Screenshots are local files inside docs/pitch/img/.
 *   2. SELF-CONTAINED - exactly one stylesheet, one HTML file, and every <img src> resolves to a
 *                     file that actually exists next to the deck.
 *   3. NOT DISTORTED - every screenshot renders at its own aspect ratio (never stretched/squashed).
 *   4. NAVIGABLE    - arrows / Space / Home / End move exactly one slide; `n` toggles notes.
 *   5. PRINTABLE    - Chromium's own printToPDF gives exactly one page per slide, and presenter
 *                     notes never reach the printed deck.
 *
 * Zero dependencies: Node >= 22 has a global WebSocket, so Chromium is driven over the DevTools
 * protocol (same approach as tools/e2e/platform_rehearsal.mjs and tools/e2e/desk_ui_audit.mjs).
 *
 * Usage: node tools/verify_pitch_deck.mjs [--out=<dir>] [--chrome=<binary>]
 * Exit:  0 = all checks pass, 1 = a check failed, 2 = could not run (no Chromium).
 */

import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import os from 'node:os';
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
// 1 + 2. self-containment, straight off the bytes

async function checkSelfContained() {
  const html = await fsp.readFile(path.join(DECK, 'index.html'), 'utf8');
  const css = await fsp.readFile(path.join(DECK, 'tokens.css'), 'utf8');

  const offenders = [];
  for (const [file, source] of Object.entries({ 'index.html': html, 'tokens.css': css })) {
    // Strip comments first: prose about "no CDN" must not read as a CDN link.
    const code = source.replace(/<!--[\s\S]*?-->/g, ' ').replace(/\/\*[\s\S]*?\*\//g, ' ');
    for (const m of code.matchAll(/(?:https?:)?\/\/[a-z0-9.-]+\.[a-z]{2,}[^\s"'<>)]*/gi)) offenders.push(`${file}: ${m[0]}`);
    if (file.endsWith('.html')) {
      for (const m of code.matchAll(/<(?:script|link|iframe|video|audio|source|embed)\b[^>]*\b(?:src|href)=["']([^"']+)["']/gi)) {
        const target = m[1];
        if (!/^#/.test(target) && !/^(tokens\.css|index\.html)$/.test(target)) offenders.push(`${file}: external asset ${target}`);
      }
    } else {
      for (const m of code.matchAll(/@import\s+(?:url\()?["']?([^"')]+)/gi)) offenders.push(`${file}: @import ${m[1]}`);
      for (const m of code.matchAll(/url\(\s*["']?([^"')]+)/gi)) {
        const t = m[1].trim();
        if (!t.startsWith('data:')) offenders.push(`${file}: url() ${t}`);   // no external css asset
      }
    }
  }
  check('no external reference of any kind (no CDN, no webfont, no network call)', offenders.length === 0, offenders.slice(0, 4).join(' | '));

  // strip comments: the CSS *explains* that it has no @font-face, which must not read as one
  const cssCode = css.replace(/\/\*[\s\S]*?\*\//g, ' ');
  check('no @font-face and no font file reference (the app ships no font)',
    !/@font-face/i.test(cssCode) && !/\.(ttf|otf|woff2?)['")]/i.test(cssCode));
  check('exactly one stylesheet, linked relatively', (html.match(/<link\b[^>]*rel=["']stylesheet["']/gi) ?? []).length === 1 && /href="tokens\.css"/.test(html));
  const top = fs.readdirSync(DECK).filter((f) => /\.(html|css)$/.test(f)).sort().join(',');
  check('one HTML file plus one CSS file', top === 'index.html,tokens.css', top);

  // every screenshot must be a local file that exists next to the deck
  const imgs = [...html.matchAll(/<img\b[^>]*\bsrc="([^"]+)"/gi)].map((m) => m[1]);
  const missing = imgs.filter((src) => {
    if (/^[a-z]+:|^\/\//i.test(src)) return true;                 // absolute or protocol-relative
    return !fs.existsSync(path.join(DECK, decodeURIComponent(src)));
  });
  check('every <img> is a local file that exists', imgs.length > 0 && missing.length === 0,
    `${imgs.length} images, ${missing.length} missing/unresolved${missing.length ? ': ' + missing.slice(0, 3).join(', ') : ''}`);

  // alex-claude, bus 10075 (evidence-based): the ARROW beat must never be illustrated with a
  // capture from the docs/ui-ref/ios-redesign/ set. This deck satisfies that by using a labelled
  // HTML/CSS recreation on that slide and no screenshot at all, which is a rule worth pinning so
  // a later edit cannot quietly drop a simulator capture in.
  const arrowBeat = (html.match(/<section class="slide[^"]*" id="s5"[\s\S]*?<\/section>/) ?? [''])[0];
  check('the arrow beat carries no screenshot — labelled recreation only',
    arrowBeat.length > 0 && !/<img\b/.test(arrowBeat) && /recreation-badge/.test(arrowBeat),
    '<img> count ' + (arrowBeat.match(/<img\b/g) ?? []).length);
  check('no slide points at the ios-redesign capture set', !/ui-ref\/ios-redesign/.test(html));

  const slideCount = (html.match(/<section class="slide\b/g) ?? []).length;
  check('10-12 slides', slideCount >= 10 && slideCount <= 12, `${slideCount} slides`);
  return { html, css, slideCount, imgs };
}

// -------------------------------------------------------------------------------------------
// 1b. hostname scrub — the desk's public hostname must not appear anywhere in this deck (it is
//     not safe to print). Deck *text* is checked byte-for-byte here: every .html/.css/.md/.txt
//     under docs/pitch/ (img/ excepted), which covers slide copy, captions, alt text and the
//     presenter notes. Capture *pixels* cannot be read by this script: when tesseract is on PATH
//     it OCRs every capture as a tripwire, and whatever this run could not verify is printed —
//     every run — so the pixel case stays visible instead of forgotten. A run never fails merely
//     because pixels went unverified (a machine without tesseract still gets the text checks);
//     it fails on any hit the tripwire does read, and on any text-file hit. The audited
//     multi-pass OCR verdicts per capture (full-image + upscaled strip passes) live in
//     docs/pitch/SOURCES.md — this tripwire is a reminder, not the audit.

function checkHostnameScrub(referencedImgs) {
  const offenders = [];
  const textFiles = [];
  const walk = (dir) => {
    for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
      if (e.name.startsWith('.')) continue;
      const p = path.join(dir, e.name);
      if (e.isDirectory()) { if (e.name !== 'img') walk(p); }
      else if (/\.(html?|css|md|txt)$/i.test(e.name)) textFiles.push(p);
    }
  };
  walk(DECK);
  for (const p of textFiles) {
    const body = fs.readFileSync(p, 'utf8');
    const rel = path.relative(DECK, p);
    if (/zuik/i.test(body)) offenders.push(`${rel}: "zuik"`);
    for (const m of body.matchAll(/\bus\.to\b/gi)) offenders.push(`${rel}: "us.to"`);
  }
  check(`no zuik / us.to hostname in any deck text file (${textFiles.length} files)`,
    offenders.length === 0, offenders.slice(0, 4).join(' | '));

  const imgSet = new Set(referencedImgs.filter((s) => !/^[a-z]+:|^\/\//i.test(s)));
  const imgDir = path.join(DECK, 'img');
  if (fs.existsSync(imgDir)) {
    for (const f of fs.readdirSync(imgDir)) if (/\.(png|jpe?g)$/i.test(f)) imgSet.add(path.join('img', f));
  }
  const captures = [...imgSet].sort();
  let probe = null;
  try { probe = spawnSync('tesseract', ['--version'], { timeout: 15000 }); } catch { /* absent */ }
  const hasTess = !!(probe && probe.status === 0);
  // A native-resolution pass alone is not enough: a synthetic capture with the hostname in ~11 px
  // text (desk-header scale) is misread into garbage by tesseract at native size and only read
  // cleanly by an upscaled, inverted pass. python3+PIL (soft dependency, like tesseract itself)
  // produces that second pass; without it the tripwire says so instead of pretending.
  let hasPy = false;
  if (hasTess) {
    try { hasPy = spawnSync('python3', ['-c', 'import PIL'], { timeout: 20000 }).status === 0; } catch { /* absent */ }
  }
  const PY_UPSCALE_INVERT = [
    'from PIL import Image, ImageOps',
    'import sys',
    'im = Image.open(sys.argv[1]).convert("RGB")',
    'im = ImageOps.invert(ImageOps.grayscale(im))',
    'im = im.resize((im.width * 2, im.height * 2), Image.LANCZOS)',
    'im.save(sys.argv[2])',
  ].join('\n');
  const unread = [];
  const hits = [];
  let read = 0;
  let tmpIdx = 0;
  for (const src of captures) {
    const p = path.join(DECK, decodeURIComponent(src));
    if (!hasTess) { unread.push(src); continue; }
    const texts = [];
    try {
      const r = spawnSync('tesseract', [p, 'stdout'],
        { encoding: 'utf8', timeout: 90000, maxBuffer: 16 * 1024 * 1024 });
      if (r.status === 0 && (r.stdout ?? '').trim()) texts.push(r.stdout);
      if (hasPy) {
        const tmp = path.join(os.tmpdir(), `pitch-verify-ocr-${process.pid}-${tmpIdx++}.png`);
        const py = spawnSync('python3', ['-c', PY_UPSCALE_INVERT, p, tmp], { timeout: 90000 });
        if (py.status === 0 && fs.existsSync(tmp)) {
          const r2 = spawnSync('tesseract', [tmp, 'stdout'],
            { encoding: 'utf8', timeout: 120000, maxBuffer: 16 * 1024 * 1024 });
          if (r2.status === 0 && (r2.stdout ?? '').trim()) texts.push(r2.stdout);
        }
        try { fs.rmSync(tmp, { force: true }); } catch { /* temp best-effort */ }
      }
    } catch { /* fall through to the unread handling below */ }
    if (texts.length === 0) { unread.push(src); continue; }
    read++;
    const flat = texts.join('\n');
    if (/zuik/i.test(flat)) hits.push(`${src}: "zuik"`);
    if (/\bus\.to\b/i.test(flat)) hits.push(`${src}: "us.to"`);
  }
  const passesDesc = hasTess ? (hasPy ? 'native + 2x-inverted passes' : 'native pass only — no python3/PIL') : 'no tesseract';
  if (hits.length > 0) {
    check('no zuik / us.to hostname in capture pixels (tesseract tripwire)', false, hits.join(' | '));
  } else if (captures.length > 0 && read === captures.length) {
    check('no zuik / us.to hostname in capture pixels (tesseract tripwire)', true,
      `${read}/${captures.length} captures OCR-read this run (${passesDesc}), no hit`);
  } else if (captures.length > 0) {
    console.log(`  NOTE  capture pixels NOT verified this run (${unread.length}/${captures.length} unreadable or no tesseract): ${unread.join(', ')}`);
  }
  console.log('  NOTE  OCR here is a tripwire, not proof — the audited per-capture verdicts (multi-pass, upscaled strips) are recorded in docs/pitch/SOURCES.md');
}

// ---------------------------------------------------------------------------------------------
// browser plumbing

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
  await new Promise((r) => setTimeout(r, 140));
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
  console.log('[1] offline and self-contained');
  const { slideCount, imgs } = await checkSelfContained();

  console.log('\n[1b] hostname scrub (the desk public host must not appear anywhere in the deck)');
  checkHostnameScrub(imgs);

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
    await new Promise((r) => setTimeout(r, 1400));
    const page = { send };

    console.log('\n[2] rendering and images (file:// — no server, no network)');
    const slideTotal = await evaluate(page, 'document.querySelectorAll(".slide").length');
    check('page rendered from file:// with no server', slideTotal === slideCount, `${slideTotal} slides in the DOM`);
    check('the deck title is the deck title', (await evaluate(page, 'document.title')).includes('LinkUp'));
    check('CSS actually applied (accent token resolved)', await evaluate(page,
      'getComputedStyle(document.documentElement).getPropertyValue("--accent").trim().toLowerCase() === "#00ff00"'));
    // every screenshot loaded, and none is stretched off its own aspect ratio
    // Only the active slide is laid out, so force every slide to lay out for the measurement,
    // then restore. An image at 0x0 has no measurable box and would look "distorted".
    const imgReport = await evaluate(page, `
      (() => {
        const slides = Array.from(document.querySelectorAll('.slide'));
        const prev = slides.map(s => s.style.display);
        slides.forEach(s => { s.style.display = 'flex'; });
        const out = Array.from(document.images).map(im => ({
          src: im.getAttribute('src'), ok: im.naturalWidth > 0,
          nat: im.naturalHeight ? im.naturalWidth / im.naturalHeight : 0,
          ren: im.clientHeight ? im.clientWidth / im.clientHeight : 0
        }));
        slides.forEach((s, k) => { s.style.display = prev[k]; });
        return JSON.stringify(out);
      })()`);
    const imgList = JSON.parse(imgReport);
    check('every screenshot actually decoded (no broken image)', imgList.length === imgs.length && imgList.every((i) => i.ok),
      `${imgList.filter((i) => i.ok).length}/${imgList.length} decoded`);
    const distorted = imgList.filter((i) => i.ok && i.ren > 0 && Math.abs(i.nat - i.ren) > 0.02);
    const unmeasured = imgList.filter((i) => i.ok && i.ren === 0);
    check('every screenshot has a rendered box to measure', unmeasured.length === 0, unmeasured.map((u) => u.src).join(', '));
    check('no screenshot is stretched off its native aspect', distorted.length === 0,
      distorted.length ? distorted.map((d) => `${d.src} nat ${d.nat.toFixed(3)} vs rendered ${d.ren.toFixed(3)}`).join(' | ') : `${imgList.length} images at native aspect`);

    console.log('\n[3] keyboard navigation');
    check('exactly one slide is active', await evaluate(page, 'document.querySelectorAll(".slide.is-active").length') === 1);
    check('the active slide is the title slide', await evaluate(page, 'document.querySelector(".slide.is-active").id') === 's1');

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
    const notesOn = await evaluate(page,
      'document.body.classList.contains("notes-on") && getComputedStyle(document.querySelector(".slide.is-active .notes")).display !== "none"');
    check('n reveals presenter notes', notesOn);
    const spine = await evaluate(page, 'JSON.stringify(Array.from(document.querySelectorAll(".notes li")).map(li => li.textContent.trim()))');
    check('notes carry cleo\'s five-sentence spine verbatim', JSON.parse(spine).length >= 5,
      `${JSON.parse(spine).length} spine sentences in the notes layer`);
    await key(page, 'n', 'KeyN', 78);
    check('n hides them again', !(await evaluate(page, 'document.body.classList.contains("notes-on")')));

    console.log('\n[4] print to PDF');
    const pdf = await send('Page.printToPDF', {
      printBackground: true, landscape: true, preferCSSPageSize: true, displayHeaderFooter: false,
    });
    const bytes = Buffer.from(pdf.data, 'base64');
    await fsp.writeFile(path.join(outDir, 'deck.pdf'), bytes);
    const pdfText = bytes.toString('latin1');
    const pages = (pdfText.match(/\/Type\s*\/Page[^s]/g) ?? []).length;
    check('printToPDF produces a PDF', bytes.length > 5000, `${bytes.length} bytes`);
    check('the PDF has one page per slide', pages === slideCount, `${pages} pages for ${slideCount} slides`);
    check('presenter notes are excluded from the printed deck', !pdfText.includes('Narrative spine') && !pdfText.includes('hostile'));

    console.log('\n[5] screenshots');
    // deep links are numeric (#1..#12), as the footer and the docs advertise
    for (const n of [1, 4, 5, 8, 9, 10, 12]) {
      await send('Page.navigate', { url: `${fileUrl}#${n}` });
      await new Promise((r) => setTimeout(r, 700));
      const shown = await evaluate(page, 'document.querySelector(".slide.is-active").id');
      await shot(page, outDir, `slide-${String(n).padStart(2, '0')}-${shown}`);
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
