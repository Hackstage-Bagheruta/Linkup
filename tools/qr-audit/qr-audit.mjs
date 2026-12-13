#!/usr/bin/env node
// Differential evidence generator for the LinkUp §8 QR pairing payload.
//
// Runs the iOS transcription (tools/qr-audit/ios_qr.mjs) and the Android
// transcription (tools/qr-audit/android_qr.mjs) over the same input matrix and prints
// where the two platforms disagree. Exit code is always 0: this is an evidence
// report, not a gate. The gate is tools/qr-audit/qr-pairing.test.mjs.
//
//   node tools/qr-audit/qr-audit.mjs
//
// See docs/ops/QR-PAIRING-AUDIT-IOS.md for the failure-mode catalogue this feeds.

import * as ios from './ios_qr.mjs';
import * as android from './android_qr.mjs';

const A = 'a1a1a1a1a1a1a1a1';
const C = 'c3c3c3c3c3c3c3c3';
const PK = 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a';
const EMOJI = '\u{1F3B5}'; // 🎵 4 UTF-8 bytes, astral (surrogate pair in UTF-16)

/** App-level entry points, i.e. what each app really does with a scanned/pasted string. */
function iosAppLevel(raw) {
  const r = ios.handleURIString(raw);
  if (!r.ok) return { accepted: false, value: ios.describeQRError(r.error) };
  return { accepted: true, value: describePayload(r.payload) };
}

function androidAppLevel(raw) {
  const r = android.parse(raw);
  if (!r.ok) return { accepted: false, value: r.message };
  return { accepted: true, value: describePayload(r.payload) };
}

function describePayload(p) {
  if (p.kind === 'pair') return `pair id=${ios.hexString(p.userId)} n=${JSON.stringify(p.displayName)}`;
  return `org kid=${p.keyId} l=${JSON.stringify(p.label)}`;
}

const cases = [
  // --- canonical / happy path ---------------------------------------------
  ['M-01', 'SPEC §8.1 example', `linkup://pair?v=1&id=${A}&n=Alex%21`],
  ['M-02', '%20 space in name', `linkup://pair?v=1&id=${A}&n=Alex%20Doe%21`],
  ['M-03', 'multi-byte name (Ana Ștefan)', `linkup://pair?v=1&id=${A}&n=Ana%20%C8%98tefan`],
  ['M-04', 'raw (unencoded) BMP non-ASCII', `linkup://pair?v=1&id=${A}&n=Ana Ștefan`],
  ['M-05', 'raw (unencoded) astral emoji', `linkup://pair?v=1&id=${A}&n=${EMOJI}`],
  ['M-06', 'literal %25 in name', `linkup://pair?v=1&id=${A}&n=100%25`],
  ['M-07', 'name with encoded =', `linkup://pair?v=1&id=${A}&n=A%3DB`],
  ['M-08', 'unknown extra parameter', `linkup://pair?v=1&id=${A}&n=Alex&extra=1`],
  ['M-09', 'duplicate n (last wins)', `linkup://pair?v=1&id=${A}&n=First&n=Second`],
  ['M-10', 'name exactly 32 bytes', `linkup://pair?v=1&id=${A}&n=${'x'.repeat(32)}`],
  ['M-11', 'name 33 bytes', `linkup://pair?v=1&id=${A}&n=${'x'.repeat(33)}`],
  ['M-12', '8 emoji = 32 bytes', `linkup://pair?v=1&id=${A}&n=${encodeURIComponent(EMOJI.repeat(8))}`],

  // --- whitespace / padding ----------------------------------------------
  ['M-13', 'trailing newline + leading spaces around URI', `  \n linkup://pair?v=1&id=${A}&n=Alex%21 \n\n`],
  ['M-14', 'name percent-encoded spaces only (n=%20%20)', `linkup://pair?v=1&id=${A}&n=%20%20`],
  ['M-15', 'name raw spaces only (n=   )', `linkup://pair?v=1&id=${A}&n=   `],
  ['M-16', 'name with trailing encoded space', `linkup://pair?v=1&id=${A}&n=Alex%20`],
  ['M-17', 'name with encoded newline', `linkup://pair?v=1&id=${A}&n=Alex%0ABob`],
  ['M-18', 'name with encoded ideographic space', `linkup://pair?v=1&id=${A}&n=%E3%80%80`],

  // --- URL shape ----------------------------------------------------------
  ['M-19', 'trailing slash on host', `linkup://pair/?v=1&id=${A}&n=Alex`],
  ['M-20', 'no query at all', 'linkup://pair'],
  ['M-21', 'empty query', 'linkup://pair?'],
  ['M-22', 'trailing & in query', `linkup://pair?v=1&id=${A}&n=Alex&`],
  ['M-23', 'field without =', `linkup://pair?v=1&id=${A}&n=Alex&junk`],
  ['M-24', 'uppercase scheme', `LINKUP://pair?v=1&id=${A}&n=Alex`],
  ['M-25', 'single slash', `linkup:/pair?v=1&id=${A}&n=Alex`],
  ['M-26', 'empty host', `linkup://?v=1&id=${A}&n=Alex`],
  ['M-27', 'unknown host', `linkup://friend?v=1&id=${A}&n=Alex`],
  ['M-28', 'nested :// inside name', `linkup://pair?v=1&id=${A}&n=http://x`],

  // --- version ------------------------------------------------------------
  ['M-29', 'v=2', `linkup://pair?v=2&id=${A}&n=Alex`],
  ['M-30', 'v=01', `linkup://pair?v=01&id=${A}&n=Alex`],
  ['M-31', 'v missing', `linkup://pair?id=${A}&n=Alex`],
  ['M-32', 'V=1 (uppercase key)', `linkup://pair?V=1&id=${A}&n=Alex`],
  ['M-33', 'v=1 twice, last bad', `linkup://pair?v=1&v=2&id=${A}&n=Alex`],

  // --- id validation ------------------------------------------------------
  ['M-34', 'uppercase id', `linkup://pair?v=1&id=${A.toUpperCase()}&n=Alex`],
  ['M-35', 'short id', 'linkup://pair?v=1&id=a1a1&n=Alex'],
  ['M-36', 'reserved all-zero id', 'linkup://pair?v=1&id=0000000000000000&n=Alex'],
  ['M-37', 'reserved all-ff id', 'linkup://pair?v=1&id=ffffffffffffffff&n=Alex'],
  ['M-38', 'non-hex id', 'linkup://pair?v=1&id=zzzzzzzzzzzzzzzz&n=Alex'],
  ['M-39', 'missing id', `linkup://pair?v=1&n=Alex`],
  ['M-40', 'missing n', `linkup://pair?v=1&id=${A}`],
  ['M-41', 'empty n', `linkup://pair?v=1&id=${A}&n=`],
  ['M-42', 'truncated percent escape in n (=Alex%2)', `linkup://pair?v=1&id=${A}&n=Alex%2`],
  ['M-43', 'bare percent in n (=100%)', `linkup://pair?v=1&id=${A}&n=100%`],
  ['M-44', 'invalid UTF-8 in n (=%C0%AF)', `linkup://pair?v=1&id=${A}&n=%C0%AF`],
  ['M-45', 'raw & in n', `linkup://pair?v=1&id=${A}&n=A&B`],
  ['M-46', 'plus instead of %20 in n', `linkup://pair?v=1&id=${A}&n=Alex+Doe`],

  // --- self pair & repeats ------------------------------------------------
  ['M-47', 'own id (self pair)', `linkup://pair?v=1&id=${C}&n=Me`],

  // --- organizer ----------------------------------------------------------
  ['M-48', 'SPEC §8.2 example', `linkup://org?v=1&kid=1&pk=${PK}&l=Main%20Stage`],
  ['M-49', 'kid with leading +', `linkup://org?v=1&kid=+5&pk=${PK}&l=Ops`],
  ['M-50', 'kid=007', `linkup://org?v=1&kid=007&pk=${PK}&l=Ops`],
  ['M-51', 'kid=256', `linkup://org?v=1&kid=256&pk=${PK}&l=Ops`],
  ['M-52', 'kid=-0', `linkup://org?v=1&kid=-0&pk=${PK}&l=Ops`],
  ['M-53', 'label blank (l=%20)', `linkup://org?v=1&kid=1&pk=${PK}&l=%20`],
  ['M-54', 'pk uppercase', `linkup://org?v=1&kid=1&pk=${PK.toUpperCase()}&l=Ops`],
  ['M-55', 'l missing', `linkup://org?v=1&kid=1&pk=${PK}`],
];

function pad(s, n) {
  s = String(s);
  return s.length >= n ? s.slice(0, n - 1) + '…' : s + ' '.repeat(n - s.length);
}

const rows = [];
let divergences = 0;
for (const [id, label, uri] of cases) {
  const i = iosAppLevel(uri);
  const a = androidAppLevel(uri);
  const agree = i.accepted === a.accepted && (!i.accepted || i.value === a.value);
  if (!agree) divergences++;
  rows.push({ id, label, uri, i, a, agree });
}

console.log('LinkUp §8 QR payload — iOS vs Android differential replay');
console.log('iOS  : ios_qr.mjs     (transcription of ios/LinkUp/Protocol/IdentityCodec.swift:196-271)');
console.log('Andr : android_qr.mjs (transcription of android/…/protocol/QrPayloadCodec.kt:56-100)');
console.log('input: the string a scanner/paste field hands to the app-level import function\n');
console.log('NOTE: a transcription replays the *code paths*; it is not the compiled app.');
console.log('      Camera, Vision/AVFoundation and UIKit behaviour are NOT covered here.\n');

for (const r of rows) {
  const status = r.agree ? 'AGREE' : 'DIVERGE';
  console.log(`${status}  ${r.id}  ${r.label}`);
  console.log(`        uri: ${JSON.stringify(r.uri)}`);
  console.log(`        iOS: ${r.i.accepted ? 'ACCEPT ' : 'REJECT '} ${r.i.value}`);
  console.log(`        And: ${r.a.accepted ? 'ACCEPT ' : 'REJECT '} ${r.a.value}`);
}

console.log(`\n${rows.length} inputs, ${divergences} divergent.`);
console.log('\n-- encode direction (each platform generating its own QR) ---------------');
const encodeCases = [
  ['E-01', 'plain', 'Alex!'],
  ['E-02', 'trailing space', 'Alex '],
  ['E-03', 'leading space', ' Alex'],
  ['E-04', 'internal double space', 'Alex  Doe'],
  ['E-05', '40 ASCII bytes (over cap)', 'x'.repeat(40)],
  ['E-06', '9 emoji = 36 bytes (over cap)', EMOJI.repeat(9)],
  ['E-07', 'name with %', '100% Alex'],
  ['E-08', 'name with & and =', 'A&B=C'],
];
const idBytes = Uint8Array.from([0xa1, 0xa1, 0xa1, 0xa1, 0xa1, 0xa1, 0xa1, 0xa1]);
let encDivergences = 0;
for (const [id, label, name] of encodeCases) {
  const iosUri = ios.encodeURI({ kind: 'pair', userId: idBytes, displayName: name });
  const androidUri = android.encodeFriendPair(idBytes, name);
  const same = iosUri === androidUri;
  if (!same) encDivergences++;
  console.log(`${same ? 'AGREE' : 'DIVERGE'}  ${id}  ${label}`);
  console.log(`        iOS: ${iosUri}`);
  console.log(`        And: ${androidUri}`);
}
console.log(`\n${encodeCases.length} encode inputs, ${encDivergences} divergent.`);
console.log(`\nTOTAL divergent inputs: ${divergences + encDivergences}`);
