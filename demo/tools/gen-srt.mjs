#!/usr/bin/env node
// Builds demo/out/linkup-walkthrough.srt from shots/captions.json.
// The same file is both the sidecar and the source ffmpeg burns in, so the burned captions and
// the .srt can never disagree.

import { readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const DEMO = resolve(HERE, '..');
const { cue } = JSON.parse(readFileSync(join(DEMO, 'shots', 'captions.json'), 'utf8'));

const stamp = (sec) => {
  const ms = Math.round(sec * 1000);
  const h = Math.floor(ms / 3600000);
  const m = Math.floor((ms % 3600000) / 60000);
  const s = Math.floor((ms % 60000) / 1000);
  const r = ms % 1000;
  return `${String(h).padStart(2, '0')}:${String(m).padStart(2, '0')}:${String(s).padStart(2, '0')},${String(r).padStart(3, '0')}`;
};

const errors = [];
cue.forEach((c, i) => {
  if (!(c.to > c.from)) errors.push(`cue ${i + 1}: end ${c.to} is not after start ${c.from}`);
  if (i > 0 && c.from < cue[i - 1].to) errors.push(`cue ${i + 1}: overlaps cue ${i} (${c.from} < ${cue[i - 1].to})`);
  if (!c.text || !c.text.trim()) errors.push(`cue ${i + 1}: empty text`);
  if (/[<>]/.test(c.text)) errors.push(`cue ${i + 1}: angle brackets break the subtitle filter`);
});
if (errors.length) {
  console.error(`captions.json is invalid:\n  ${errors.join('\n  ')}`);
  process.exit(1);
}

const srt = cue
  .map((c, i) => `${i + 1}\n${stamp(c.from)} --> ${stamp(c.to)}\n${c.text.trim()}\n`)
  .join('\n');

const out = join(DEMO, 'out', 'linkup-walkthrough.srt');
mkdirSync(dirname(out), { recursive: true });
writeFileSync(out, srt);
console.log(`out/linkup-walkthrough.srt  ${cue.length} cues  ${Buffer.byteLength(srt)} bytes  last cue ends ${stamp(cue[cue.length - 1].to)}`);
