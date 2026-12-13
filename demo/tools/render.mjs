#!/usr/bin/env node
// LinkUp demo pipeline — renders every cut from shots/cuts.json.
//
// Determinism rules:
//   * every frame is a pure function of (scene, t); nothing reads the wall clock
//   * fixed viewport, fixed device scale factor, fixed local font stack
//   * fixed encoder settings, bitexact muxing, no metadata, no timestamps
//   * no network: non-file requests are blocked in the page, scenes embed their data
//
// Resource rules (this workstation is shared with other agents):
//   * ONE Chromium browser and ONE page per worker for a whole slice — never one process per frame
//   * exactly ONE Chromium browser with ONE page, so one Chromium tree and one ffmpeg at a time
//   * ffmpeg is recycled every --segment frames (default 30) so a crash costs seconds
//   * ffmpeg gets -threads 2; frames are streamed over stdin, never held in RAM
//   * rendering waits while the host is short of memory (--min-free-mb, default 2048)
//   * every child is killed on normal exit, error, SIGINT and SIGTERM
//
// Capture path: the playwright npm module is not installed and cannot be installed offline, so the
// bundled Chromium binary is driven directly over the DevTools Protocol (tools/cdp.mjs), one page
// per worker, clock set by evaluating JS between screenshots. There is no per-frame process path.

import { spawn } from 'node:child_process';
import { mkdirSync, readFileSync, readdirSync, writeFileSync, existsSync, rmSync, statSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { tmpdir, cpus } from 'node:os';
import { openPage, killAllChildren, liveChildren } from './cdp.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const DEMO = resolve(HERE, '..');
const CONFIG = JSON.parse(readFileSync(join(DEMO, 'shots', 'cuts.json'), 'utf8'));

const HARD_MAX_WORKERS = 1;          // one browser, one page: this host is shared with other agents
const args = process.argv.slice(2);
const command = args[0] ?? 'all';
const only = args.filter((a) => !a.startsWith('--') && a !== command);
const workersFlag = args.find((a) => a.startsWith('--workers='));
const segmentFlag = args.find((a) => a.startsWith('--segment='));
const minFreeFlag = args.find((a) => a.startsWith('--min-free-mb='));
const WORKERS = 1;                  // fixed: never more than one Chromium tree from this pipeline
const _requestedWorkers = Number(workersFlag?.split('=')[1] ?? 1); // accepted and ignored, for clarity
const SEGMENT = Math.max(24, Number(segmentFlag?.split('=')[1] ?? 30));
const MIN_FREE_MB = Number(minFreeFlag?.split('=')[1] ?? 2048);

if (!process.env.TMPDIR || process.env.TMPDIR === '/tmp') {
  console.error('refusing to run: set TMPDIR=$HOME/.cache/tmp (never /tmp)');
  process.exit(2);
}

const FFMPEG_CHILDREN = new Set();
let shuttingDown = false;

/** Kills every child we started — browsers and encoders — on any exit path. */
function shutdown(code) {
  if (shuttingDown) return;
  shuttingDown = true;
  for (const p of FFMPEG_CHILDREN) { try { p.kill('SIGKILL'); } catch { /* gone */ } }
  FFMPEG_CHILDREN.clear();
  killAllChildren();
  process.exit(code);
}
process.on('exit', () => { for (const p of FFMPEG_CHILDREN) { try { p.kill('SIGKILL'); } catch { /* gone */ } } killAllChildren(); });
process.on('SIGINT', () => { console.error('\ninterrupted — killing children'); shutdown(130); });
process.on('SIGTERM', () => { console.error('\nterminated — killing children'); shutdown(143); });
process.on('uncaughtException', (e) => { console.error('fatal:', e?.message ?? e); shutdown(1); });
process.on('unhandledRejection', (e) => { console.error('fatal:', e?.message ?? e); shutdown(1); });

// ---- memory guard -------------------------------------------------------------------------
const memAvailableMb = () => {
  try {
    const m = /MemAvailable:\s+(\d+) kB/.exec(readFileSync('/proc/meminfo', 'utf8'));
    return m ? Number(m[1]) / 1024 : Infinity;
  } catch { return Infinity; }
};

async function waitForMemory(minMb, why) {
  let warned = false;
  for (;;) {
    const free = memAvailableMb();
    if (free >= minMb) return free;
    if (!warned) {
      console.error(`pausing: ${free.toFixed(0)} MB available, resumed at ${minMb} MB (${why})`);
      warned = true;
    }
    await new Promise((r) => setTimeout(r, 3000));
  }
}

/**
 * Start-up gate. This host is shared, and a render is discretionary load: below the threshold we
 * refuse to start at all rather than wait and then pile on. Exit code 3 so a Makefile can tell
 * "refused" apart from "crashed".
 */
function requireMemoryAtStartup(minMb) {
  const free = memAvailableMb();
  if (free >= minMb) return free;
  console.error(`refusing to start: ${free.toFixed(0)} MB available, need ${minMb} MB.`);
  console.error('  This host is shared with other agents. A render is discretionary load.');
  console.error(`  Wait for a quieter moment, or lower the gate: node demo/tools/render.mjs ${command} --min-free-mb=<n>`);
  process.exit(3);
}

const chromes = [
  process.env.LINKUP_CHROMIUM,
  `${process.env.HOME}/.cache/ms-playwright/chromium-1259/chrome-linux64/chrome`,
  `${process.env.HOME}/.cache/ms-playwright/chromium-1259/chrome-linux/chrome`,
].filter(Boolean);
const chromePath = chromes.find((p) => existsSync(p));
if (!chromePath) {
  console.error(`Chromium not found. Looked in:\n  ${chromes.join('\n  ')}\nSet LINKUP_CHROMIUM to override.`);
  process.exit(2);
}

const sceneUrl = (cut, t) => `${pathToFileURL(join(DEMO, cut.scene)).href}?t=${t.toFixed(6)}`;

function x264Args(cut, extra = []) {
  return [
    '-c:v', 'libx264',
    '-preset', cut.preset ?? 'medium',
    '-crf', String(cut.crf ?? 18),
    '-pix_fmt', 'yuv420p',
    '-profile:v', 'high',
    '-level', '4.2',
    '-x264-params', 'threads=2:sliced-threads=0:force-cfr=1',
    '-threads', '2',
    '-g', String((cut.fps ?? 30) * 2),
    '-keyint_min', String(cut.fps ?? 30),
    '-sc_threshold', '0',
    '-colorspace', 'bt709', '-color_primaries', 'bt709', '-color_trc', 'bt709',
    '-fflags', '+bitexact', '-flags:v', '+bitexact', '-map_metadata', '-1',
    '-movflags', '+faststart',
    ...extra,
  ];
}

function spawnFfmpeg(cut, segPath) {
  const recut = { ...cut };
  const ff = spawn('ffmpeg', [
    '-hide_banner', '-loglevel', 'error', '-y',
    '-f', 'image2pipe', '-framerate', String(cut.fps), '-c:v', 'png', '-i', '-',
    ...(cut.subtitles && existsSync(join(DEMO, cut.subtitles))
      ? ['-vf', `subtitles=${cut.subtitles}:force_style='${CONFIG.captionStyle}'`]
      : []),
    ...x264Args(recut),
    segPath,
  ], { stdio: ['pipe', 'inherit', 'inherit'] });
  FFMPEG_CHILDREN.add(ff);
  ff.on('exit', () => FFMPEG_CHILDREN.delete(ff));
  ff.done = new Promise((res, rej) => ff.on('exit', (c) => (c === 0 ? res() : rej(new Error(`ffmpeg exited ${c} (${segPath})`)))));
  return ff;
}

function concat(segPaths, outPath, listPath) {
  writeFileSync(listPath, segPaths.map((p) => `file '${p}'`).join('\n') + '\n');
  return new Promise((res, rej) => {
    const p = spawn('ffmpeg', [
      '-hide_banner', '-loglevel', 'error', '-y',
      '-f', 'concat', '-safe', '0', '-i', listPath,
      '-c', 'copy', '-fflags', '+bitexact', '-flags:v', '+bitexact', '-map_metadata', '-1',
      '-movflags', '+faststart', outPath,
    ], { stdio: 'inherit' });
    FFMPEG_CHILDREN.add(p);
    p.on('exit', (c) => { FFMPEG_CHILDREN.delete(p); return c === 0 ? res() : rej(new Error(`concat failed for ${outPath}`)); });
  });
}

/**
 * Renders one contiguous slice [from, to) of a cut with a single browser and a single page.
 * Local cuts stream PNGs into ffmpeg (recycled every SEGMENT frames); remote cuts write PNGs
 * to disk, skipping frames a previous run already produced.
 */
async function renderSlice(cut, from, to, opts) {
  const { mode, partDir, frameDir } = opts;
  await waitForMemory(MIN_FREE_MB, 'before opening a browser');

  const page = await openPage({ chromePath, url: sceneUrl(cut, from / cut.fps), width: cut.width, height: cut.height });
  const segments = [];
  let ff = null;
  let segFrom = from;

  try {
    const meta = await page.meta();
    if (Math.abs(meta.duration - cut.duration) > 1e-9) {
      throw new Error(`${cut.id}: scene declares ${meta.duration}s, cuts.json says ${cut.duration}s`);
    }

    for (let i = from; i < to; i++) {
      if (mode === 'remote') {
        const target = join(frameDir, `${String(i).padStart(5, '0')}.png`);
        if (existsSync(target)) continue;                        // resume after a crash
        await page.renderAt(i / cut.fps);
        writeFileSync(target, await page.screenshot('png'));
        continue;
      }

      if (!ff) {
        const segPath = join(partDir, `${cut.id}-${String(i).padStart(5, '0')}.mp4`);
        ff = spawnFfmpeg(cut, segPath);
        segments.push(segPath);
        segFrom = i;
      }
      await page.renderAt(i / cut.fps);
      const png = await page.screenshot('png');
      if (!ff.stdin.write(png)) await new Promise((r) => ff.stdin.once('drain', r));

      const segLen = i - segFrom + 1;
      const last = i === to - 1;
      if (!last && segLen >= SEGMENT) {
        ff.stdin.end();
        await ff.done;
        ff = null;
      }
      if (i % 120 === 0) await waitForMemory(MIN_REQ, 'while rendering');
    }

    if (ff) { ff.stdin.end(); await ff.done; ff = null; }
  } finally {
    if (ff) { try { ff.stdin.end(); } catch { /* noop */ } try { ff.kill('SIGKILL'); } catch { /* noop */ } }
    await page.closePage().catch(() => {});
    await page.close().catch(() => {});
  }
  return segments;
}

const MIN_REQ = Math.max(1024, Math.round(MIN_FREE_MB / 2));

// ---- stills-only mode (contact sheet + review frames) --------------------------------------
if (command === 'stills') {
  const free0 = requireMemoryAtStartup(MIN_FREE_MB);
  const dir = join(DEMO, 'out', 'stills');
  mkdirSync(dir, { recursive: true });
  const t0 = Date.now();
  for (const cut of selected) {
    const page = await openPage({ chromePath, url: sceneUrl(cut, 0), width: cut.width, height: cut.height });
    try {
      for (const t of cut.stills ?? []) {
        await page.renderAt(t);
        writeFileSync(join(dir, `${cut.id}-${t.toFixed(2).replace('.', '_')}.png`), await page.screenshot('png'));
      }
    } finally {
      await page.closePage().catch(() => {});
      await page.close().catch(() => {});
    }
    console.log(`  stills ${cut.id}: ${(cut.stills ?? []).length} frames`);
  }
  console.log(`done in ${((Date.now() - t0) / 1000).toFixed(1)}s · ${free0.toFixed(0)} MB free · ${liveChildren().length} browser(s) still open`);
  process.exit(0);
}

// ---- planning -----------------------------------------------------------------------------
const selected = CONFIG.cuts.filter((c) => only.length === 0 || only.includes(c.id));
if (selected.length === 0) {
  console.error(`no cut matched: ${only.join(', ')}; known: ${CONFIG.cuts.map((c) => c.id).join(', ')}`);
  process.exit(2);
}

const plans = selected.map((cut) => {
  const frames = Math.round(cut.duration * cut.fps);
  const slices = [];
  const per = Math.ceil(frames / WORKERS);
  for (let from = 0; from < frames; from += per) slices.push([from, Math.min(from + per, frames)]);
  const partDir = join(DEMO, 'out', '.parts');
  mkdirSync(partDir, { recursive: true });
  const frameDir = join(DEMO, 'out', 'frames', cut.id);
  if (cut.encode === 'remote') mkdirSync(frameDir, { recursive: true });
  return { cut, frames, slices, partDir, frameDir, outPath: join(DEMO, cut.out) };
});

// ---- start-up budget check ----------------------------------------------------------------
const freeNow = requireMemoryAtStartup(MIN_FREE_MB);
const totalFrames = plans.reduce((n, p) => n + p.frames, 0);
console.log(`LinkUp demo pipeline — ${selected.map((c) => c.id).join(', ')}`);
console.log(`  capture: CDP loop, 1 browser + 1 page per worker · workers ${WORKERS} · ${totalFrames} frames · segment ${SEGMENT}`);
console.log(`  memory: ${freeNow.toFixed(0)} MB available, holding at >= ${MIN_FREE_MB} MB`);

const started = Date.now();
const queue = [];
for (const plan of plans) plan.slices.forEach(([from, to], i) => queue.push({ plan, from, to, i }));

const results = new Map();   // plan -> segments[]
let nextTask = 0;
async function drain() {
  for (;;) {
    const idx = nextTask++;
    if (idx >= queue.length) return;
    const t = queue[idx];
    const segs = await renderSlice(t.plan.cut, t.from, t.to, {
      mode: t.plan.cut.encode === 'remote' ? 'remote' : 'local',
      partDir: t.plan.partDir,
      frameDir: t.plan.frameDir,
    });
    const list = results.get(t.plan) ?? [];
    results.set(t.plan, list.concat(segs));
    const done = Array.from(results.values()).reduce((n, s) => n + s.length, 0);
    if (done % 4 === 0) console.log(`  … ${done} segment(s) done, ${memAvailableMb().toFixed(0)} MB free`);
  }
}
await Promise.all(Array.from({ length: Math.min(WORKERS, queue.length) }, drain));

// ---- finish -------------------------------------------------------------------------------
for (const plan of plans) {
  mkdirSync(dirname(plan.outPath), { recursive: true });
  if (plan.cut.encode === 'remote') {
    const have = readdirSync(plan.frameDir).filter((f) => f.endsWith('.png')).length;
    if (have !== plan.frames) throw new Error(`${plan.cut.id}: ${have}/${plan.frames} frames on disk`);
    await new Promise((res, rej) => {
      const p = spawn('bash', [join(DEMO, 'encode-remote.sh'),
        '--frames', plan.frameDir, '--out', plan.outPath,
        '--fps', String(plan.cut.fps), '--cut', plan.cut.id,
        '--gpu-cq', String(plan.cut.gpuCq ?? 21)], { stdio: 'inherit', env: { ...process.env } });
      FFMPEG_CHILDREN.add(p);
      p.on('exit', (c) => { FFMPEG_CHILDREN.delete(p); return c === 0 ? res() : rej(new Error(`encode-remote.sh exited ${c}`)); });
    });
    rmSync(plan.frameDir, { recursive: true, force: true });
  } else {
    const segs = (results.get(plan) ?? []).sort();
    await concat(segs, plan.outPath, join(plan.partDir, `${plan.cut.id}.txt`));
    for (const s of segs) rmSync(s, { force: true });
  }
  const how = plan.cut.encode === 'remote' ? 'GPU h264_nvenc' : 'local libx264';
  const size = statSync(plan.outPath).size;
  console.log(`  ${plan.cut.id.padEnd(12)} ${plan.cut.width}x${plan.cut.height} ${plan.cut.fps}fps ${plan.frames} frames [${how}] -> ${plan.cut.out} (${(size / 1048576).toFixed(1)} MB, ${((Date.now() - started) / 1000).toFixed(0)}s elapsed)`);
}

// ---- stills -------------------------------------------------------------------------------
const stillCuts = selected.filter((c) => (c.stills ?? []).length);
if (stillCuts.length) {
  const dir = join(DEMO, 'out', 'stills');
  mkdirSync(dir, { recursive: true });
  for (const cut of stillCuts) {
    await waitForMemory(MIN_REQ, 'before the stills pass');
    const page = await openPage({ chromePath, url: sceneUrl(cut, 0), width: cut.width, height: cut.height });
    try {
      for (const t of cut.stills) {
        await page.renderAt(t);
        writeFileSync(join(dir, `${cut.id}-${t.toFixed(2).replace('.', '_')}.png`), await page.screenshot('png'));
      }
    } finally {
      await page.closePage().catch(() => {});
      await page.close().catch(() => {});
    }
  }
}

console.log(`done in ${((Date.now() - started) / 1000).toFixed(0)}s · ${memAvailableMb().toFixed(0)} MB free · ${liveChildren().length} browser(s) still open`);
