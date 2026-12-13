#!/usr/bin/env node
/**
 * DESK-UI-REFINE audit harness (task b3c35333).
 *
 * Renders the REAL organizer desk in headless Chromium and measures the things a stylesheet
 * review cannot: computed contrast against the effective (composited) background, real tap-target
 * boxes, the type scale actually in use, spacing rhythm, sibling alignment, and whether the
 * loading / empty / error / degraded states are visually distinguishable.
 *
 * It serves organizer-web/ from disk and answers /org/v1/* from the repo's own fixture
 * (organizer-web/fixtures/seed.json), so the desk is populated without booting server/org and
 * nothing in the shipped app is modified, stubbed or imported by the page.
 *
 * Zero dependencies: Node >= 22 has a global WebSocket, so Chromium is driven over the DevTools
 * protocol exactly like tools/e2e/platform_rehearsal.mjs does.
 *
 * Usage:
 *   node tools/e2e/desk_ui_audit.mjs [--out=<dir>] [--web=<dir>] [--chrome=<binary>] [--label=before]
 * Exit codes: 0 = measured, 2 = could not run (no Chromium / page did not reach the desk).
 */

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HOME = process.env.HOME ?? '';
const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '../..');
const nowMs = () => Number(process.hrtime.bigint() / 1000000n);

const MODES = ['ok', 'empty', 'degraded'];

const VIEWPORTS = [
  { name: 'desktop-1440x900', width: 1440, height: 900, mobile: false },
  { name: 'mobile-390x844', width: 390, height: 844, mobile: true },
];

function parseArgs(argv) {
  const args = {};
  for (const item of argv.slice(2)) {
    const match = item.match(/^--([^=]+)(?:=(.*))?$/);
    if (match) args[match[1]] = match[2] ?? true;
  }
  return args;
}

// ---------------------------------------------------------------------------------------------
// Fixture-backed server: organizer-web/ static + /org/v1 from fixtures/seed.json

const MIME = {
  '.html': 'text/html; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.svg': 'image/svg+xml',
};

/**
 * A structurally valid BCAST frame, so the announcement history shows the desk's honest
 * "structure ok / signature not re-verified" state instead of a pile of synthetic frame faults.
 * Header 38 B + payload + Ed25519 signature 64 B (organizer-web/domain.js FRAME).
 */
function bcastFrameHex({ createdAtSec, ttlSec = 1800, keyId = 1, kind = 0x01, hopCount = 0, payloadBytes = 16 }) {
  const total = 38 + 8 * hopCount + payloadBytes + 64;
  const bytes = new Uint8Array(total);
  bytes[0] = 0x01; // version
  bytes[1] = 0x03; // type: BCAST
  bytes[3] = hopCount;
  bytes[4] = 4; // max hops
  bytes[14] = (createdAtSec >>> 24) & 0xff;
  bytes[15] = (createdAtSec >>> 16) & 0xff;
  bytes[16] = (createdAtSec >>> 8) & 0xff;
  bytes[17] = createdAtSec & 0xff;
  bytes[18] = (ttlSec >>> 8) & 0xff;
  bytes[19] = ttlSec & 0xff;
  [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88].forEach((value, index) => { bytes[20 + index] = value; });
  bytes.fill(0xff, 28, 36); // broadcast dst
  bytes[36] = (payloadBytes >>> 8) & 0xff;
  bytes[37] = payloadBytes & 0xff;
  const payloadStart = 38 + 8 * hopCount;
  bytes[payloadStart] = keyId;
  bytes[payloadStart + 1] = kind;
  for (let index = 2; index < payloadBytes; index += 1) bytes[payloadStart + index] = 0x20 + (index % 0x40);
  bytes.fill(0xcd, total - 64); // the desk never claims to verify this
  return Buffer.from(bytes).toString('hex');
}

/** Turn the bundled seed into the DTO shapes CONTRACT v0 hands the desk. */
function apiFixtures(seed) {
  const nowSec = Math.floor(Date.now() / 1000);
  // GET /org/v1/reports carries BOTH `state` (LOW-6 lifecycle) and `status` (organizer workflow).
  const lifecycle = ['active', 'escalated', 'resolved', 'expired'];
  const reports = seed.reports.map((report, index) => {
    const state = lifecycle[index % lifecycle.length];
    return {
      ...report,
      state,
      status: state === 'resolved' || state === 'expired'
        ? 'dismissed'
        : state === 'escalated' ? 'new' : 'new',
      votes_yes: report.yes,
      votes_no: report.no,
      coarse_latlon: report.lat && report.lon ? [Number(report.lat), Number(report.lon)] : null,
    };
  });
  const heat = {
    snapshot_at: nowSec - 10,
    ttl_sec: seed.heat.ttl_sec,
    zones: seed.heat.zones.map((zone) => ({ zone_id: zone.zone_id, level: zone.level, reporters: zone.reporters })),
    frame_hex: 'ab'.repeat(64),
  };
  const announcements = seed.announcements.map((item, index) => ({
    id: item.id ?? `a${index}`,
    title: item.title,
    body: item.body,
    priority: item.priority ?? 0,
    audience: item.audience ?? { kind: 'all' },
    created_ts: item.created_ts ?? nowSec - 3600,
    expires_ts: item.expires_ts ?? nowSec + 3600,
    frame_hex: bcastFrameHex({ createdAtSec: item.created_ts ?? nowSec - 3600 }),
    sig: 'cd'.repeat(64),
  }));
  // GET /org/v1/venues: a GeoJSON FeatureCollection, so the venue map draws real geometry.
  // The seed only carries POI rows, and the shipped desk correctly degrades to
  // "venue geometry unavailable" without this. Placed inside the bundled nibiru bbox.
  const BBOX = [28.616575, 43.951519, 28.65606, 43.976042];
  const [x0, y0, x1, y1] = BBOX;
  const cx = (x0 + x1) / 2;
  const cy = (y0 + y1) / 2;
  const rx = (x1 - x0) * 0.36;
  const ry = (y1 - y0) * 0.34;
  const features = [{
    type: 'Feature',
    id: 'venue-area',
    properties: { name: seed.venue?.name ?? 'Venue', kind: 'area' },
    geometry: { type: 'Polygon', coordinates: [[[x0, y0], [x1, y0], [x1, y1], [x0, y1], [x0, y0]]] },
  }];
  (seed.heat?.zones ?? []).slice(0, 2).forEach((zone, index) => {
    const angle = index * Math.PI;
    features.push({
      type: 'Feature',
      id: `stage-${index}`,
      properties: { name: zone.name ?? `Stage ${index}`, kind: 'stage' },
      geometry: {
        type: 'Polygon',
        coordinates: [[
          [cx + Math.cos(angle) * rx * 0.4, cy + Math.sin(angle) * ry * 0.4],
          [cx + Math.cos(angle) * rx * 0.4 + rx * 0.22, cy + Math.sin(angle) * ry * 0.4],
          [cx + Math.cos(angle) * rx * 0.4 + rx * 0.22, cy + Math.sin(angle) * ry * 0.4 + ry * 0.18],
          [cx + Math.cos(angle) * rx * 0.4, cy + Math.sin(angle) * ry * 0.4 + ry * 0.18],
          [cx + Math.cos(angle) * rx * 0.4, cy + Math.sin(angle) * ry * 0.4],
        ]],
      },
    });
  });
  (seed.venues?.pois ?? []).forEach((poi, index) => {
    const angle = (index / Math.max(1, seed.venues.pois.length)) * Math.PI * 2;
    features.push({
      type: 'Feature',
      id: poi.poi_id,
      properties: { poi_id: poi.poi_id, name: poi.name, kind: poi.kind, status: poi.status },
      geometry: {
        type: 'Point',
        coordinates: [cx + Math.cos(angle) * rx * 0.72, cy + Math.sin(angle) * ry * 0.72],
      },
    });
  });
  return { reports, heat, announcements, venues: { type: 'FeatureCollection', features } };
}

/**
 * `mode`:
 *   ok        - everything answers (the populated desk)
 *   empty     - everything answers 200 with empty collections (the honest empty desk)
 *   degraded  - the panels cannot answer 5xx (the error/degraded desk)
 */
function startServer(webDir, fixtures, mode = 'ok') {
  const server = http.createServer((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    const send = (status, body, type = 'application/json; charset=utf-8') => {
      res.writeHead(status, { 'content-type': type, 'cache-control': 'no-store' });
      res.end(body);
    };

    if (url.pathname === '/org/v1/session') {
      if (req.method === 'POST') return send(200, JSON.stringify({ token: 'audit-token', role: 'organizer', expires_ts: Math.floor(Date.now() / 1000) + 3600 }));
      return send(200, JSON.stringify({ ok: true }));
    }

    const answer = (okBody, failCode) => {
      if (mode === 'empty') return send(200, JSON.stringify(Array.isArray(okBody) ? [] : { zones: [], pois: [] }));
      if (mode === 'degraded') return send(503, JSON.stringify({ error: failCode }));
      return send(200, JSON.stringify(okBody));
    };

    if (url.pathname === '/org/v1/reports') return answer(fixtures.reports, 'unavailable');
    if (url.pathname === '/org/v1/heat') return answer(fixtures.heat, 'heat_not_deployed');
    if (url.pathname === '/org/v1/announcements') {
      if (req.method === 'POST') return send(200, JSON.stringify({ id: 'new-1', frame_hex: 'ab'.repeat(64), sig: 'cd'.repeat(64) }));
      return answer(fixtures.announcements, 'unavailable');
    }
    if (url.pathname === '/org/v1/venues') return answer(fixtures.venues, 'unavailable');
    if (url.pathname.startsWith('/org/v1/')) return send(200, JSON.stringify({}));

    const rel = url.pathname === '/' ? 'index.html' : url.pathname.replace(/^\//, '');
    const file = path.join(webDir, rel);
    if (!file.startsWith(webDir)) return send(403, 'no');
    try {
      const body = fs.readFileSync(file);
      return send(200, body, MIME[path.extname(file)] ?? 'application/octet-stream');
    } catch {
      return send(404, 'not found', 'text/plain');
    }
  });
  return new Promise((resolve) => {
    server.listen(0, '127.0.0.1', () => resolve({ server, port: server.address().port }));
  });
}

// ---------------------------------------------------------------------------------------------
// Chromium + DevTools protocol (no playwright, no puppeteer, no npm)

const CHROME_CANDIDATES = [
  path.join(HOME, '.cache/ms-playwright/chromium-1259/chrome-linux64/chrome'),
  '/usr/bin/ungoogled-chromium',
  '/usr/bin/chromium',
  '/usr/bin/chromium-browser',
  '/usr/bin/google-chrome',
  '/usr/bin/google-chrome-stable',
];

function findChrome(explicit) {
  for (const candidate of [explicit, ...CHROME_CANDIDATES].filter(Boolean)) {
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      return candidate;
    } catch {
      // keep looking
    }
  }
  return null;
}

async function launchChrome({ binary, userDataDir }) {
  const child = spawn(binary, [
    '--headless=new',
    '--remote-debugging-port=0',
    `--user-data-dir=${userDataDir}`,
    '--no-first-run',
    '--no-default-browser-check',
    '--disable-gpu',
    '--disable-dev-shm-usage',
    '--disable-extensions',
    '--disable-background-networking',
    '--disable-sync',
    '--metrics-recording-only',
    '--mute-audio',
    '--hide-scrollbars',
    '--force-device-scale-factor=1',
    '--force-color-profile=srgb',
    'about:blank',
  ], { stdio: ['ignore', 'pipe', 'pipe'], detached: true });
  const stderrChunks = [];
  child.stderr.on('data', (chunk) => {
    stderrChunks.push(String(chunk));
    if (stderrChunks.join('').length > 8000) stderrChunks.splice(0, stderrChunks.length - 20);
  });
  const activePortFile = path.join(userDataDir, 'DevToolsActivePort');
  const deadline = nowMs() + 30000;
  while (nowMs() < deadline) {
    if (child.exitCode !== null) throw new Error(`Chromium exited early (${child.exitCode}): ${stderrChunks.join('').slice(-600)}`);
    try {
      const lines = fs.readFileSync(activePortFile, 'utf8').split('\n').filter(Boolean);
      if (lines.length >= 2) return { child, wsUrl: `ws://127.0.0.1:${lines[0]}${lines[1]}` };
    } catch {
      // not written yet
    }
    await new Promise((r) => setTimeout(r, 100));
  }
  throw new Error('Chromium never wrote DevToolsActivePort');
}

function connectCdp(wsUrl, timeoutMs = 15000) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(wsUrl);
    const timer = setTimeout(() => reject(new Error(`CDP websocket did not open within ${timeoutMs} ms`)), timeoutMs);
    let nextId = 0;
    const pending = new Map();
    ws.onopen = () => {
      clearTimeout(timer);
      resolve({
        send(method, params = {}, sessionId = undefined) {
          const id = ++nextId;
          const promise = new Promise((res, rej) => pending.set(id, { res, rej, method }));
          ws.send(JSON.stringify(sessionId ? { id, method, params, sessionId } : { id, method, params }));
          return promise;
        },
        close() {
          try {
            ws.close();
          } catch {
            // ignore
          }
        },
      });
    };
    ws.onerror = () => {
      clearTimeout(timer);
      reject(new Error('CDP websocket errored'));
    };
    ws.onclose = () => {
      for (const { rej, method } of pending.values()) rej(new Error(`CDP socket closed while waiting for ${method}`));
      pending.clear();
    };
    ws.onmessage = (event) => {
      let msg;
      try {
        msg = JSON.parse(typeof event.data === 'string' ? event.data : String(event.data));
      } catch {
        return;
      }
      if (msg.id && pending.has(msg.id)) {
        const entry = pending.get(msg.id);
        pending.delete(msg.id);
        if (msg.error) entry.rej(new Error(`${entry.method}: ${msg.error.message} (${msg.error.code})`));
        else entry.res(msg.result);
      }
    };
  });
}

async function openPage(client, viewport) {
  const { targetId } = await client.send('Target.createTarget', { url: 'about:blank' });
  const { sessionId } = await client.send('Target.attachToTarget', { targetId, flatten: true });
  const send = (method, params = {}) => client.send(method, params, sessionId);
  await send('Page.enable');
  await send('Runtime.enable');
  await send('Emulation.setDeviceMetricsOverride', {
    width: viewport.width,
    height: viewport.height,
    deviceScaleFactor: 1,
    mobile: viewport.mobile,
  });
  return { targetId, sessionId, send };
}

async function evaluate(page, expression, { timeoutMs = 25000 } = {}) {
  const result = await Promise.race([
    page.send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true }),
    new Promise((_, reject) => setTimeout(() => reject(new Error(`evaluate timed out: ${expression.slice(0, 80)}`)), timeoutMs)),
  ]);
  if (result.exceptionDetails) {
    const desc = result.exceptionDetails.exception?.description || result.exceptionDetails.text || 'exception';
    throw new Error(`page exception: ${String(desc).split('\n')[0]}`);
  }
  return result.result?.value;
}

async function waitFor(page, expression, { timeoutMs = 25000, label = expression } = {}) {
  const deadline = nowMs() + timeoutMs;
  let lastError = null;
  while (nowMs() < deadline) {
    try {
      const value = await evaluate(page, expression);
      if (value) return value;
    } catch (err) {
      lastError = err;
    }
    await new Promise((r) => setTimeout(r, 150));
  }
  throw new Error(`timed out waiting for ${label}${lastError ? ` (${lastError.message})` : ''}`);
}

/** Screenshot one element, scrolled into view, so the report can show a single screen. */
async function elementScreenshot(page, outDir, name, selector) {
  const rect = await evaluate(page, `(() => {
    const el = document.querySelector(${JSON.stringify("")} + ${JSON.stringify(selector)});
    if (!el) return null;
    el.scrollIntoView({ block: 'center' });
    const r = el.getBoundingClientRect();
    // captureScreenshot with captureBeyondViewport uses page coordinates, not viewport ones.
    return {
      x: Math.max(0, Math.floor(r.left + window.scrollX)),
      y: Math.max(0, Math.floor(r.top + window.scrollY)),
      width: Math.ceil(r.width),
      height: Math.ceil(r.height),
    };
  })()`);
  if (!rect || rect.width < 2 || rect.height < 2) return null;
  await new Promise((r) => setTimeout(r, 200));
  const { data } = await page.send('Page.captureScreenshot', { format: 'png', captureBeyondViewport: true, clip: { ...rect, scale: 1 } });
  const file = path.join(outDir, `${name}.png`);
  await fsp.writeFile(file, Buffer.from(data, 'base64'));
  return file;
}

async function screenshot(page, outDir, name) {
  const { data } = await page.send('Page.captureScreenshot', { format: 'png', captureBeyondViewport: false });
  const file = path.join(outDir, `${name}.png`);
  await fsp.writeFile(file, Buffer.from(data, 'base64'));
  return file;
}

// ---------------------------------------------------------------------------------------------
// The measurement itself: runs inside the page.

const MEASURE_JS = String.raw`
(() => {
  const out = { contrast: [], tapTargets: [], typeScale: {}, spacing: {}, alignment: {}, table: {}, wording: {}, states: {}, primaryActions: [], fieldStyles: [] };

  const visible = (el) => {
    const r = el.getBoundingClientRect();
    const cs = getComputedStyle(el);
    return r.width > 0 && r.height > 0 && cs.visibility !== 'hidden' && cs.display !== 'none' && cs.opacity !== '0';
  };
  const parse = (c) => {
    const m = String(c).match(/rgba?\(([\d.]+),\s*([\d.]+),\s*([\d.]+)(?:,\s*([\d.]+))?\)/);
    return m ? [+m[1], +m[2], +m[3], m[4] === undefined ? 1 : +m[4]] : null;
  };
  const lum = (rgb) => {
    const s = rgb.map((v) => { v /= 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); });
    return 0.2126 * s[0] + 0.7152 * s[1] + 0.0722 * s[2];
  };
  const ratio = (a, b) => { const la = lum(a), lb = lum(b); const hi = Math.max(la, lb), lo = Math.min(la, lb); return (hi + 0.05) / (lo + 0.05); };
  const rgbCss = (rgb) => 'rgb(' + rgb.map((v) => Math.round(v)).join(',') + ')';

  // Composite every layer from the element up to the first opaque background.
  const effectiveBg = (el) => {
    const layers = [];
    let node = el;
    while (node && node.nodeType === 1) {
      const c = parse(getComputedStyle(node).backgroundColor);
      if (c && c[3] > 0.001) {
        layers.push(c);
        if (c[3] >= 0.999) break;
      }
      node = node.parentElement;
    }
    let base = [8, 9, 8];
    for (let i = layers.length - 1; i >= 0; i--) {
      const l = layers[i];
      base = [0, 1, 2].map((k) => l[k] * l[3] + base[k] * (1 - l[3]));
    }
    return base;
  };

  // MARK: contrast of every rendered text run
  const seen = new Set();
  const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  let textNode;
  while ((textNode = walker.nextNode())) {
    const text = textNode.nodeValue.replace(/\s+/g, ' ').trim();
    if (!text) continue;
    const el = textNode.parentElement;
    if (!el || !visible(el) || seen.has(el)) continue;
    seen.add(el);
    const cs = getComputedStyle(el);
    const fg = parse(cs.color);
    if (!fg) continue;
    const bg = effectiveBg(el);
    const composited = fg[3] >= 0.999 ? [fg[0], fg[1], fg[2]] : [0, 1, 2].map((k) => fg[k] * fg[3] + bg[k] * (1 - fg[3]));
    const size = parseFloat(cs.fontSize);
    const weight = Number(cs.fontWeight) || 400;
    const large = size >= 24 || (size >= 18.66 && weight >= 700);
    const need = large ? 3 : 4.5;
    const got = ratio(composited, bg);
    out.contrast.push({
      text: text.slice(0, 48),
      selector: el.tagName.toLowerCase() + (el.className && typeof el.className === 'string' ? '.' + el.className.trim().split(/\s+/).join('.') : ''),
      fg: rgbCss(composited), bg: rgbCss(bg), size, weight,
      ratio: Math.round(got * 100) / 100, need, pass: got >= need,
    });
  }

  // MARK: tap targets
  const interactive = document.querySelectorAll('a[href], button, select, input, textarea, [role="button"], summary, [tabindex="0"]');
  for (const el of interactive) {
    if (!visible(el)) continue;
    if (el.classList.contains('skip-link')) { /* measured, but off-canvas until focused */ }
    const r = el.getBoundingClientRect();
    // A native checkbox/radio is 13px by design; its <label> is the real hit target.
    const row = el.closest('.check-row');
    const rowRect = row ? row.getBoundingClientRect() : null;
    const hitW = Math.max(r.width, rowRect ? rowRect.width : 0);
    const hitH = Math.max(r.height, rowRect ? rowRect.height : 0);
    out.tapTargets.push({
      tag: el.tagName.toLowerCase(),
      id: el.id || null,
      cls: typeof el.className === 'string' ? el.className.trim() : '',
      label: (el.getAttribute('aria-label') || el.textContent || el.value || el.placeholder || '').replace(/\s+/g, ' ').trim().slice(0, 34),
      w: Math.round(r.width * 10) / 10,
      h: Math.round(r.height * 10) / 10,
      hitW: Math.round(hitW * 10) / 10,
      hitH: Math.round(hitH * 10) / 10,
      under44: hitH < 44 || hitW < 44,
    });
  }

  // MARK: are the form controls actually styled? (a control that matches no rule renders raw)
  const STYLED = 'input[type="text"],input[type="search"],input[type="password"],input[type="number"],select,textarea';
  out.fieldStyles = [];
  for (const el of document.querySelectorAll('input, select, textarea')) {
    const cs = getComputedStyle(el);
    const r = el.getBoundingClientRect();
    out.fieldStyles.push({
      id: el.id || null,
      type: el.getAttribute('type') || 'MISSING',
      matchesFieldRule: el.matches(STYLED),
      borderWidth: cs.borderWidth,
      borderStyle: cs.borderStyle,
      padding: cs.padding,
      background: cs.backgroundColor,
      borderRadius: cs.borderRadius,
      fontSize: cs.fontSize,
      w: Math.round(r.width), h: Math.round(r.height),
    });
  }

  // MARK: type scale actually in use
  const sizes = {};
  const sizeWalker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  while ((textNode = sizeWalker.nextNode())) {
    const text = textNode.nodeValue.replace(/\s+/g, ' ').trim();
    if (!text) continue;
    const el = textNode.parentElement;
    if (!el || !visible(el)) continue;
    const cs = getComputedStyle(el);
    const size = parseFloat(cs.fontSize);
    const weight = Number(cs.fontWeight) || 400;
    const key = size + 'px/' + weight;
    if (!sizes[key]) sizes[key] = { size, weight, count: 0, sample: text.slice(0, 30) };
    sizes[key].count += 1;
  }
  out.typeScale = sizes;

  // MARK: spacing rhythm of the card/panel family
  const spacingTargets = ['.report-card', '.panel', '.section-head', '.filters', '.metric', '.sent-row', '.heat-cell', '.empty'];
  for (const sel of spacingTargets) {
    const el = document.querySelector(sel);
    if (!el || !visible(el)) continue;
    const cs = getComputedStyle(el);
    out.spacing[sel] = {
      marginTop: cs.marginTop, marginBottom: cs.marginBottom,
      paddingTop: cs.paddingTop, paddingRight: cs.paddingRight,
      paddingBottom: cs.paddingBottom, paddingLeft: cs.paddingLeft,
      gap: cs.gap, borderRadius: cs.borderRadius, fontSize: cs.fontSize,
    };
  }
  const list = document.querySelector('.report-list');
  if (list) out.spacing['.report-list.gap'] = getComputedStyle(list).gap;
  const panels = [...document.querySelectorAll('.panel')];
  if (panels.length) out.spacing['.panel.padding'] = getComputedStyle(panels[0]).padding;

  // MARK: button label centring (a 44px button must centre its text, not push it to the floor)
  out.buttonText = [];
  for (const el of document.querySelectorAll('button, .filter-chip, a.skip-link')) {
    if (!visible(el)) continue;
    const box = el.getBoundingClientRect();
    const range = document.createRange();
    range.selectNodeContents(el);
    const ink = range.getBoundingClientRect();
    if (!ink.height) continue;
    out.buttonText.push({
      id: el.id || null,
      label: el.textContent.replace(/\s+/g, ' ').trim().slice(0, 24),
      boxH: Math.round(box.height * 10) / 10,
      inkH: Math.round(ink.height * 10) / 10,
      above: Math.round((ink.top - box.top) * 10) / 10,
      below: Math.round((box.bottom - ink.bottom) * 10) / 10,
      centred: Math.abs((ink.top - box.top) - (box.bottom - ink.bottom)) <= 2,
    });
  }

  // MARK: alignment of sibling cards per column
  const columns = { '.left-column': null, '.right-column': null };
  for (const sel of Object.keys(columns)) {
    const col = document.querySelector(sel);
    if (!col) continue;
    const kids = [...col.children].filter(visible);
    columns[sel] = kids.map((el) => {
      const r = el.getBoundingClientRect();
      return { cls: (typeof el.className === 'string' ? el.className : '').trim().slice(0, 40), left: Math.round(r.left), right: Math.round(r.right), width: Math.round(r.width) };
    });
  }
  out.alignment = columns;

  // MARK: table density + overflow
  const table = document.querySelector('.poi-table');
  if (table) {
    const th = table.querySelector('th');
    const td = table.querySelector('td');
    const rows = [...table.querySelectorAll('tbody tr')];
    out.table = {
      thPadding: th ? getComputedStyle(th).padding : null,
      tdPadding: td ? getComputedStyle(td).padding : null,
      thFontSize: th ? getComputedStyle(th).fontSize : null,
      tdFontSize: td ? getComputedStyle(td).fontSize : null,
      rowHeights: rows.slice(0, 6).map((tr) => Math.round(tr.getBoundingClientRect().height)),
      scrollWidth: table.scrollWidth,
      clientWidth: table.clientWidth,
      overflows: table.scrollWidth > table.clientWidth + 1,
    };
  }

  // MARK: wording captured per screen region
  const text = (sel) => { const el = document.querySelector(sel); return el ? el.textContent.replace(/\s+/g, ' ').trim() : null; };
  out.wording = {
    summaryLabels: [...document.querySelectorAll('#summary .metric span')].map((el) => el.textContent.trim()),
    sectionHeadings: [...document.querySelectorAll('.section-head h2')].map((el) => el.textContent.trim()),
    statusFilterOptions: [...document.querySelectorAll('#status-filter option')].map((el) => el.textContent.trim()),
    zoneFilterOptions: [...document.querySelectorAll('#zone-filter option')].map((el) => el.textContent.trim()).slice(0, 3),
    primaryButtons: [...document.querySelectorAll('.primary-button')].filter(visible).map((el) => el.textContent.trim()),
    buttons: [...document.querySelectorAll('button')].filter(visible).map((el) => el.textContent.trim()).filter(Boolean),
    headings: [...document.querySelectorAll('h1,h2,h3')].map((el) => el.textContent.replace(/\s+/g, ' ').trim()),
    feedNote: text('#feed-note'),
    emptyMessages: [...document.querySelectorAll('.empty')].map((el) => el.textContent.replace(/\s+/g, ' ').trim().slice(0, 70)),
  };

  // MARK: are the four async states visually distinguishable?
  const styleOf = (sel) => {
    const el = document.querySelector(sel);
    if (!el) return null;
    const cs = getComputedStyle(el);
    return { borderStyle: cs.borderStyle, borderColor: cs.borderColor, color: cs.color, background: cs.backgroundColor, fontSize: cs.fontSize };
  };
  out.states = {
    hasBusyStyle: [...document.styleSheets].some((sheet) => {
      try { return [...sheet.cssRules].some((rule) => String(rule.selectorText || '').includes('aria-busy')); } catch { return false; }
    }),
    empty: styleOf('.empty'),
    error: styleOf('.form-status[data-tone="error"]'),
    ok: styleOf('.form-status[data-tone="ok"]'),
    degraded: styleOf('.stale-badge[data-state="stale"]'),
    banner: styleOf('.banner'),
  };

  // MARK: how many primary actions compete per screen
  const screens = {
    'report-list': document.querySelector('#report-list'),
    compose: document.querySelector('#announcement-form'),
    history: document.querySelector('.sent-block'),
    'crowd-heat': document.querySelector('#heat-grid'),
    'sign-in': document.querySelector('#login-form'),
  };
  for (const [name, root] of Object.entries(screens)) {
    if (!root) continue;
    const primaries = [...root.querySelectorAll('.primary-button')].filter(visible);
    if (primaries.length) out.primaryActions.push({ screen: name, count: primaries.length, labels: primaries.map((el) => el.textContent.trim()) });
  }

  return out;
})()
`;

// ---------------------------------------------------------------------------------------------

async function measureViewport({ client, port, viewport, outDir, label, mode = 'ok' }) {
  const page = await openPage(client, viewport);
  await page.send('Page.navigate', { url: `http://127.0.0.1:${port}/index.html` });

  // Sign in through the real form so the desk renders from the (fixture-backed) API.
  await waitFor(page, `!!document.querySelector('#login-submit')`, { label: 'login form' });
  const signInShot = await screenshot(page, outDir, `${label}-${viewport.name}-signin`);
  const signInMetrics = await evaluate(page, MEASURE_JS);

  await evaluate(page, `(() => {
    const user = document.querySelector('#login-user');
    const pass = document.querySelector('#login-pass');
    user.value = 'organizer';
    pass.value = 'fixture-password';
    document.querySelector('#login-form').requestSubmit();
    return true;
  })()`);

  await waitFor(page, `document.querySelector('#desk-view') && !document.querySelector('#desk-view').hidden`, { label: 'desk view' });
  if (mode === 'ok') {
    await waitFor(page, `document.querySelectorAll('#report-list .report-card').length > 3`, { label: 'report cards' });
  } else {
    // empty/degraded: wait for the panel to settle into its no-data or error copy.
    await waitFor(page, `document.querySelector('#report-list') && document.querySelector('#report-list').textContent.trim().length > 0`, { label: 'report-list state copy' });
  }
  await new Promise((r) => setTimeout(r, 900));

  // Open a report so the detail panel and its action row are part of the measurement.
  await evaluate(page, `(() => { const c = document.querySelector('#report-list .report-card'); if (c) c.click(); return true; })()`);
  await new Promise((r) => setTimeout(r, 400));
  // Show the compose preview so the preview block is measured too.
  await evaluate(page, `(() => {
    const t = document.querySelector('#announcement-title');
    const b = document.querySelector('#announcement-body');
    if (t) t.value = 'Water point near Main Stage is closed';
    if (b) b.value = 'Crew are refilling it now. Use the north water point in the meantime.';
    const p = document.querySelector('#preview-button');
    if (p) p.click();
    return true;
  })()`);
  await new Promise((r) => setTimeout(r, 300));

  const metrics = await evaluate(page, MEASURE_JS);
  // Screenshots for the report: top of the desk, no focus ring left over from the setup clicks.
  await evaluate(page, `(() => { if (document.activeElement && document.activeElement.blur) document.activeElement.blur(); window.scrollTo(0, 0); return true; })()`);
  await new Promise((r) => setTimeout(r, 250));
  const shot = await screenshot(page, outDir, `${label}-${viewport.name}-desk`);
  await evaluate(page, `(() => { window.scrollTo(0, document.body.scrollHeight); return true; })()`);
  await new Promise((r) => setTimeout(r, 250));
  const shotBottom = await screenshot(page, outDir, `${label}-${viewport.name}-desk-bottom`);
  // The three screens the live demo uses, captured on their own.
  const screens = {};
  for (const [name, selector] of [['reports', '#report-list'], ['compose', '#announcement-form'], ['history', '.sent-block'], ['heat', '#heat-grid']]) {
    screens[name] = await elementScreenshot(page, outDir, `${label}-${viewport.name}-screen-${name}`, selector);
  }
  await evaluate(page, `(() => { window.scrollTo(0, 0); return true; })()`);

  await page.send('Page.navigate', { url: 'about:blank' });
  return { viewport, metrics, signInMetrics, shot, shotBottom, signInShot, screens };
}

/** Human-readable defect list from raw measurements. */
function findings(results) {
  const out = [];
  for (const result of results) {
    const m = result.metrics;
    const vp = result.viewport.name;
    for (const item of m.contrast.filter((c) => !c.pass)) {
      out.push({ vp, kind: 'contrast', detail: `${item.ratio}:1 (need ${item.need}) ${item.fg} on ${item.bg} @ ${item.size}px/${item.weight} — ${item.selector} "${item.text}"` });
    }
    for (const item of m.tapTargets.filter((t) => t.under44)) {
      out.push({ vp, kind: 'tap-target', detail: `hit ${item.hitW}x${item.hitH} (box ${item.w}x${item.h}) ${item.tag}${item.id ? '#' + item.id : ''}${item.cls ? '.' + item.cls.split(/\s+/).join('.') : ''} "${item.label}"` });
    }
    const sizes = Object.values(m.typeScale).filter((s) => s.size < 12);
    if (sizes.length) {
      out.push({ vp, kind: 'type-scale', detail: `${sizes.length} distinct roles under 12px: ` + sizes.map((s) => `${s.size}px/${s.weight}x${s.count}`).join(', ') });
    }
    if (m.table.overflows) out.push({ vp, kind: 'table', detail: `POI table overflows: scrollWidth ${m.table.scrollWidth} > clientWidth ${m.table.clientWidth}` });
    if (!m.states.hasBusyStyle) out.push({ vp, kind: 'state', detail: 'no [aria-busy="true"] styling: loading looks identical to an empty list' });
    for (const entry of m.primaryActions.filter((p) => p.count > 1)) {
      out.push({ vp, kind: 'primary-action', detail: `${p.count} primary buttons on screen "${p.screen}": ${p.labels.join(' | ')}` });
    }
    out.push({ vp, kind: 'wording', detail: `summary labels: ${m.wording.summaryLabels.join(' / ')}` });
  }
  return out;
}

async function main() {
  const args = parseArgs(process.argv);
  const webDir = path.resolve(args.web ? String(args.web) : path.join(REPO, 'organizer-web'));
  const label = String(args.label ?? 'run');
  const outDir = path.resolve(String(args.out ?? path.join(REPO, 'organizer-web', '.ui-audit', label)));
  await fsp.mkdir(outDir, { recursive: true });

  const binary = findChrome(args.chrome ? String(args.chrome) : undefined);
  if (!binary) {
    console.error('No Chromium found. Install one or pass --chrome=<path>.');
    process.exit(2);
  }

  const seed = JSON.parse(await fsp.readFile(path.join(webDir, 'fixtures/seed.json'), 'utf8'));
  const fixtures = apiFixtures(seed);
  const userDataDir = await fsp.mkdtemp(path.join('/tmp', 'desk-audit-'));
  const chrome = await launchChrome({ binary, userDataDir });

  let exitCode = 0;
  try {
    const client = await connectCdp(chrome.wsUrl);
    const results = [];
    for (const mode of MODES) {
      const { server, port } = await startServer(webDir, fixtures, mode);
      try {
        for (const viewport of VIEWPORTS) {
          results.push({ mode, ...(await measureViewport({ client, port, viewport, outDir, label: `${label}-${mode}`, mode })) });
        }
      } finally {
        server.close();
      }
    }
    client.close();

    const report = { label, generatedAt: new Date().toISOString(), chrome: binary, webDir, modes: MODES, viewports: VIEWPORTS.map((v) => v.name), results, findings: findings(results) };
    await fsp.writeFile(path.join(outDir, 'audit.json'), JSON.stringify(report, null, 1));

    console.log(`\n=== desk UI audit (${label}) — ${webDir}`);
    console.log(`screenshots: ${outDir}`);
    console.log(`findings: ${report.findings.length}`);
    for (const f of report.findings) console.log(`  [${f.vp}] ${f.kind}: ${f.detail}`);
    console.log('\nper-viewport counts:');
    for (const r of results) {
      const m = r.metrics;
      const tiniest = Math.min(...Object.values(m.typeScale).map((s) => s.size));
      console.log(`  ${r.mode}/${r.viewport.name}: contrast-fail=${m.contrast.filter((c) => !c.pass).length}/${m.contrast.length}  under44=${m.tapTargets.filter((t) => t.under44).length}/${m.tapTargets.length}  tiniest-type=${tiniest}px  unstyled-fields=${m.fieldStyles.filter((f) => !f.matchesFieldRule && f.type !== 'checkbox' && f.type !== 'radio').length}  table-overflow=${m.table.overflows}`);
    }
  } catch (err) {
    console.error(`audit failed: ${err.message}`);
    exitCode = 2;
  } finally {
    try {
      process.kill(-chrome.child.pid, 'SIGKILL');
    } catch {
      // already gone
    }
    await fsp.rm(userDataDir, { recursive: true, force: true }).catch(() => {});
  }
  process.exit(exitCode);
}

await main();
