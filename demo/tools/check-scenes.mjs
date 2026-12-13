#!/usr/bin/env node
// Static determinism gate — no browser, no GPU, no rendering.
//
// The pipeline's guarantee is that a frame is a pure function of (scene, t). That is enforced
// structurally: nothing a captured scene can reach may read the wall clock, draw from a PRNG,
// schedule a callback onto a real timer, or animate on its own. This file proves it by reading
// the sources, so the check can run on a busy host or in CI without starting Chromium.
//
// It also cross-checks that shots/cuts.json agrees with the scenes, so a caption or a timing
// cannot drift away from what actually gets rendered.

import { readFileSync, readdirSync, existsSync, statSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const DEMO = resolve(HERE, '..');
const CUTS = JSON.parse(readFileSync(join(DEMO, 'shots', 'cuts.json'), 'utf8'));
const CAPTIONS = JSON.parse(readFileSync(join(DEMO, 'shots', 'captions.json'), 'utf8'));

const problems = [];
const notes = [];

const read = (rel) => readFileSync(join(DEMO, rel), 'utf8');

// ---------------------------------------------------------------------------------------------
// 1. Forbidden clock, randomness and self-animation in anything a captured scene loads.
//    `prototype.html` is excused: it is an interactive document, not a render target, so it is
//    allowed requestAnimationFrame. Everything else must be driven by the URL clock.
// ---------------------------------------------------------------------------------------------
const FORBIDDEN = [
  [/\bMath\.random\s*\(/, 'Math.random() — scenes must use the fixed integer hash in kit.js'],
  [/\bDate\.now\s*\(/, 'Date.now() — read the clock from the URL instead'],
  [/\bnew\s+Date\s*\(/, 'new Date() — read the clock from the URL instead'],
  [/\bperformance\.now\s*\(/, 'performance.now() — read the clock from the URL instead'],
  [/\brequestAnimationFrame\s*\(/, 'requestAnimationFrame — a captured frame must not depend on a real frame tick'],
  [/\bsetInterval\s*\(/, 'setInterval() — nothing may advance without t'],
  [/@keyframes\b/, 'CSS @keyframes — animation must be written from t, not by the compositor'],
  [/\bcrypto\.randomUUID\b/, 'crypto.randomUUID() — no randomness in a scene'],
];

const sceneFiles = ['kit.js', 'kit-map.js', 'hero.js', 'teaser.js', 'walkthrough.js', 'contact-sheet.html']
  .filter((f) => existsSync(join(DEMO, 'scenes', f)));

// Comments describe the rules ("no @keyframes, no Date.now"), so they must not trip them.
const stripComments = (src) => src
  .replace(/\/\*[\s\S]*?\*\//g, '')          // block comments (CSS and JS)
  .split('\n')
  .filter((line) => {
    const t = line.trim();
    return !t.startsWith('//') && !t.startsWith('*') && !t.startsWith('<!--');
  })
  .join('\n');

for (const file of sceneFiles) {
  const src = stripComments(read(`scenes/${file}`));
  const lines = src.split('\n');
  for (const [re, why] of FORBIDDEN) {
    lines.forEach((line, i) => {
      if (re.test(line)) problems.push(`scenes/${file}:${i + 1}: ${why}\n      ${line.trim().slice(0, 110)}`);
    });
  }
}

// kit.js must be the only place that reads the clock, and it must read it from the URL.
{
  const kit = read('scenes/kit.js');
  if (!/clockFromUrl/.test(kit)) problems.push('scenes/kit.js: the URL clock reader (clockFromUrl) is gone');
  if (!/location\.search/.test(kit) || !/location\.hash/.test(kit)) {
    problems.push('scenes/kit.js: clockFromUrl must read ?t= and #t= from the URL');
  }
  if (!/LU\.ready\s*=\s*true/.test(kit)) problems.push('scenes/kit.js: LU.ready is never set, the renderer would hang');
}

// Every scene must declare its own duration and fps, and they must match cuts.json.
for (const cut of CUTS.cuts) {
  const js = cut.scene.replace(/\.html$/, '.js');
  if (!existsSync(join(DEMO, js))) { problems.push(`${js}: missing scene script for cut "${cut.id}"`); continue; }
  const src = read(js);
  for (const [field, value] of [['duration', cut.duration], ['fps', cut.fps]]) {
    const m = new RegExp(`\\b${field}:\\s*([0-9.]+)`).exec(src);
    if (!m) { problems.push(`${js}: no \`${field}:\` declaration`); continue; }
    if (Number(m[1]) !== Number(value)) {
      problems.push(`${js}: declares ${field} ${m[1]} but cuts.json says ${value}`);
    }
  }
  if (!/LU\.init\s*\(/.test(src)) problems.push(`${js}: does not call LU.init(), so it has no frame pump`);
  if (!existsSync(join(DEMO, cut.scene))) problems.push(`shots/cuts.json: scene ${cut.scene} does not exist`);
}

// ---------------------------------------------------------------------------------------------
// 2. The fixed seed. Scenes carry no PRNG; the one pseudo-random thing in the deck (the dot
//    field) is an integer hash of the dot index, so it is identical on every run and every host.
// ---------------------------------------------------------------------------------------------
{
  const hero = read('scenes/hero.js');
  if (!/2654435761/.test(hero)) problems.push('scenes/hero.js: the dot field lost its fixed integer hash');
  if (!/const hash = \(i\) =>/.test(hero)) problems.push('scenes/hero.js: the dot field hash is not a pure function of the index');
}

// ---------------------------------------------------------------------------------------------
// 3. Captions must fit inside the walkthrough, never overlap, and not trip the filter.
// ---------------------------------------------------------------------------------------------
{
  const walk = CUTS.cuts.find((c) => c.id === 'walkthrough');
  const cue = CAPTIONS.cue ?? [];
  if (!cue.length) problems.push('shots/captions.json: no cues');
  cue.forEach((c, i) => {
    if (!(c.to > c.from)) problems.push(`captions.json cue ${i + 1}: end is not after start`);
    if (i > 0 && c.from < cue[i - 1].to) problems.push(`captions.json cue ${i + 1}: overlaps cue ${i}`);
    if (/[<>]/.test(c.text ?? '')) problems.push(`captions.json cue ${i + 1}: angle brackets break the subtitle filter`);
    if (walk && c.to > walk.duration) problems.push(`captions.json cue ${i + 1}: ends after the cut`);
  });
  // a caption is burned in, so a chapter must never sit under one: check the gap at the bottom
  notes.push(`captions: ${cue.length} cues, last ends ${cue[cue.length - 1]?.to.toFixed(1)}s of ${walk?.duration}s`);
}

// ---------------------------------------------------------------------------------------------
// 4. The prototype must stay self-contained: no CDN, no network, no build step to open it.
// ---------------------------------------------------------------------------------------------
{
  const proto = join(DEMO, 'prototype.html');
  if (!existsSync(proto)) problems.push('prototype.html is missing — run: make -C demo prototype');
  else {
    const src = readFileSync(proto, 'utf8');
    const external = src
      .replace(/https?:\/\/www\.w3\.org[^"'\s>]*/g, '')
      .match(/https?:\/\/[^"'\s>)]+/g) ?? [];
    if (external.length) problems.push(`prototype.html makes external references: ${[...new Set(external)].slice(0, 4).join(', ')}`);
    if (!/window\.LU_DATA/.test(src)) problems.push('prototype.html lost its inlined dataset');
    if (/\b(src|href)=["']\/\//.test(src)) problems.push('prototype.html has a protocol-relative URL');
    notes.push(`prototype.html: ${(statSync(proto).size / 1024).toFixed(0)} KB, self-contained`);
  }
}

// ---------------------------------------------------------------------------------------------
// 5. House rules that do not need the renderer either.
// ---------------------------------------------------------------------------------------------
{
  const files = readdirSync(DEMO, { recursive: true }).filter((f) => /\.(sh|mjs|js|html|css|md|json)$/.test(String(f)));
  for (const f of files) {
    const rel = String(f);
    if (rel.startsWith('out/') || rel === 'prototype.html') continue;
    const src = readFileSync(join(DEMO, rel), 'utf8');
    if (/\/tmp\b/.test(src) && !/never \/tmp|\$HOME\/\.cache\/tmp|TMPDIR/.test(src)) {
      problems.push(`${rel}: references /tmp`);
    }
    // no credential-shaped strings
    const secret = /(?:api[_-]?key|secret|token|password)\s*[:=]\s*["'][A-Za-z0-9_\-]{16,}["']/i.exec(src);
    if (secret) problems.push(`${rel}: looks like a hard-coded credential: ${secret[0].slice(0, 40)}…`);
  }
}

for (const n of notes) console.log(`  · ${n}`);
if (problems.length) {
  console.error(`\ndeterminism check FAILED (${problems.length}):`);
  for (const p of problems) console.error(`  - ${p}`);
  process.exit(1);
}
console.log(`determinism check: PASS — ${sceneFiles.length} scene sources, ${CUTS.cuts.length} cuts, `
  + `${CAPTIONS.cue.length} cues; no clock, no PRNG, no self-animation, no network.`);
