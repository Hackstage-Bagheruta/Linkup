// Minimal Chrome DevTools Protocol client — no npm dependencies.
//
// The playwright npm module is not installed here and cannot be installed offline, so the
// pipeline drives the bundled Chromium binary directly. Two paths are supported by
// tools/render.mjs: this CDP loop (default, one browser process for the whole cut) and a
// one-process-per-frame fallback (`--screenshot --virtual-time-budget`).
//
// Node 22 exposes `WebSocket` globally, which is all a CDP session needs.

import { spawn } from 'node:child_process';
import { mkdtempSync, readFileSync, existsSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';

// Every browser we spawn is registered here so an exit handler can kill it. A leaked Chromium
// tree is ~14 processes, which is exactly how a render can starve the host of memory.
const LIVE = new Set();

export function liveChildren() { return [...LIVE]; }

export function killAllChildren() {
  for (const proc of LIVE) {
    try { proc.kill('SIGKILL'); } catch { /* already gone */ }
  }
  LIVE.clear();
}

const CHROME_FLAGS = [
  '--headless=new',
  '--no-sandbox',
  '--disable-gpu',
  '--hide-scrollbars',
  '--force-device-scale-factor=1',
  '--font-render-hinting=none', // grayscale AA: no subpixel colour fringing after h264 4:2:0
  '--disable-lcd-text',
  '--disable-extensions',
  '--disable-background-networking',
  '--disable-component-update',
  '--disable-default-apps',
  '--disable-sync',
  '--no-first-run',
  '--no-default-browser-check',
  '--disable-features=Translate,OptimizationHints,MediaRouter',
  '--mute-audio',
  // memory discipline: this box is shared with other agents
  '--disable-dev-shm-usage',
  '--js-flags=--max-old-space-size=256',
  '--renderer-process-limit=1',
  '--disable-background-timer-throttling',
];

class Session {
  constructor(ws) {
    this.ws = ws;
    this.nextId = 1;
    this.pending = new Map();
    this.listeners = new Map();
    ws.addEventListener('message', (ev) => {
      const msg = JSON.parse(ev.data);
      if (msg.id && this.pending.has(msg.id)) {
        const { resolve, reject } = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        if (msg.error) reject(new Error(`${msg.error.message} (${msg.error.code})`));
        else resolve(msg.result);
      } else if (msg.method) {
        for (const fn of this.listeners.get(msg.method) ?? []) fn(msg.params);
      }
    });
  }

  on(method, fn) {
    if (!this.listeners.has(method)) this.listeners.set(method, []);
    this.listeners.get(method).push(fn);
  }

  waitFor(method, timeoutMs = 15000) {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`timeout waiting for ${method}`)), timeoutMs);
      const fn = (params) => {
        clearTimeout(timer);
        const arr = this.listeners.get(method) ?? [];
        arr.splice(arr.indexOf(fn), 1);
        resolve(params);
      };
      this.on(method, fn);
    });
  }

  send(method, params = {}, sessionId) {
    const id = this.nextId++;
    const payload = { id, method, params };
    if (sessionId) payload.sessionId = sessionId;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.ws.send(JSON.stringify(payload));
    });
  }
}

function openSocket(url) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(url);
    ws.addEventListener('open', () => resolve(ws), { once: true });
    ws.addEventListener('error', (e) => reject(new Error(`websocket error: ${e?.message ?? url}`)), { once: true });
  });
}

async function connectToBrowser(chromePath, wsBudgetMs = 30000) {
  const profile = mkdtempSync(join(tmpdir(), 'lu-cdp-'));
  const child = spawn(
    chromePath,
    [...CHROME_FLAGS, '--remote-debugging-port=0', `--user-data-dir=${profile}`, 'about:blank'],
    { stdio: ['ignore', 'ignore', 'pipe'] },
  );
  LIVE.add(child);
  let stderr = '';
  child.stderr.on('data', (b) => { if (stderr.length < 65536) stderr += b.toString(); });
  child.on('exit', () => LIVE.delete(child));

  const portFile = join(profile, 'DevToolsActivePort');
  const deadline = Date.now() + wsBudgetMs;
  while (!existsSync(portFile)) {
    if (Date.now() > deadline) {
      child.kill('SIGKILL');
      LIVE.delete(child);
      throw new Error(`Chromium did not open a DevTools port in ${wsBudgetMs} ms.\n${stderr}`);
    }
    await new Promise((r) => setTimeout(r, 25));
  }
  // Line 1: port. Line 2: browser-level websocket path.
  const [port, wsPath] = readFileSync(portFile, 'utf8').split('\n');
  const ws = await openSocket(`ws://127.0.0.1:${port.trim()}${wsPath.trim()}`);
  const session = new Session(ws);

  return {
    child,
    session,
    profile,
    async close() {
      try { await session.send('Browser.close'); } catch { /* already gone */ }
      try { ws.close(); } catch { /* noop */ }
      child.kill('SIGKILL');
      try { rmSync(profile, { recursive: true, force: true }); } catch { /* noop */ }
    },
  };
}

/**
 * Opens a page at `url` with an exact viewport, waits for `window.LU.ready`, and returns a
 * frame pump. Every frame is produced by a synchronous call into the scene, never by wall-clock
 * animation, so a given (cut, t) always yields identical pixels.
 */
export async function openPage({ chromePath, url, width, height }) {
  const { child, session, close } = await connectToBrowser(chromePath);
  const { targetId } = await session.send('Target.createTarget', { url: 'about:blank' });
  const { sessionId } = await session.send('Target.attachToTarget', { targetId, flatten: true });
  const sid = sessionId;

  await session.send('Page.enable', {}, sid);
  await session.send('Emulation.setDeviceMetricsOverride', {
    width, height, deviceScaleFactor: 1, mobile: false,
  }, sid);
  // Deterministic "no network at all": block every non-file request the scene could attempt.
  try {
    await session.send('Network.enable', {}, sid);
    await session.send('Network.setBlockedURLs', { urls: ['http://*', 'https://*', 'ws://*', 'wss://*'] }, sid);
  } catch { /* optional */ }

  const loaded = session.waitFor('Page.loadEventFired', 30000);
  await session.send('Page.navigate', { url }, sid);
  await loaded;

  // Wait for fonts and the scene's own readiness flag; the scene sets LU.ready after it has
  // measured text and drawn its first frame.
  const deadline = Date.now() + 30000;
  for (;;) {
    const { result } = await session.send('Runtime.evaluate', {
      expression: 'document.fonts.status === "loaded" && !!(window.LU && window.LU.ready)',
      returnByValue: true,
    }, sid);
    if (result.value === true) break;
    if (Date.now() > deadline) { await close(); throw new Error('scene never became ready'); }
    await new Promise((r) => setTimeout(r, 20));
  }

  return {
    async renderAt(t) {
      const { result, exceptionDetails } = await session.send('Runtime.evaluate', {
        expression: `window.LU.renderAt(${Number(t).toFixed(6)})`,
        returnByValue: true,
      }, sid);
      if (exceptionDetails) throw new Error(`renderAt(${t}) failed: ${exceptionDetails.text}`);
      if (result.value !== true) throw new Error(`renderAt(${t}) did not report success`);
    },
    async screenshot(format = 'png') {
      // PNG + optimizeForSpeed: the default PNG encoder spends ~115 ms zlib-compressing a
      // 2 MP frame; the fast encoder is lossless and ~3x quicker, which is what keeps the whole
      // render inside the 10-minute budget. ffmpeg decodes it back to exact pixels.
      const params = { format, captureBeyondViewport: false, fromSurface: true };
      if (format === 'png') params.optimizeForSpeed = true;
      else params.quality = 100;
      const { data } = await session.send('Page.captureScreenshot', params, sid);
      return Buffer.from(data, 'base64');
    },
    async meta() {
      const { result } = await session.send('Runtime.evaluate', {
        expression: 'JSON.stringify({duration: LU.duration, fps: LU.fps, name: LU.cut})',
        returnByValue: true,
      }, sid);
      return JSON.parse(result.value);
    },
    async closePage() {
      try { await session.send('Page.disable', {}, sid); } catch { /* noop */ }
      try { await session.send('Target.closeTarget', { targetId }); } catch { /* noop */ }
    },
    async setViewport(w, h) {
      await session.send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: 1, mobile: false }, sid);
    },
    async evaluate(expression) {
      const { result } = await session.send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true }, sid);
      return result.value;
    },
    close,
  };
}
