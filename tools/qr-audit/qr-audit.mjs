#!/usr/bin/env node
// Differential evidence generator for the LinkUp §8 QR pairing payload — revision R2
// (main@5f5b49a, v1.3 contract: pair v=1|v=2, org v=1).
//
//   node tools/qr-audit/qr-audit.mjs
//
// Compares the iOS transcriptions (tools/qr-audit/ios_qr.mjs) with the Android ones
// (android_qr.mjs) at the *app* entry points — handleScannedQRURI / importQrUri — because
// that is what a user experiences: a payload can parse fine and still be refused, or parse
// differently. Exit code is always 0; this is an evidence report. The gate is
// tools/qr-audit/qr-pairing.test.mjs.

import * as ios from './ios_qr.mjs';
import * as android from './android_qr.mjs';

const A = 'a1a1a1a1a1a1a1a1';
const OWN = 'c3c3c3c3c3c3c3c3'; // the scanning phone's own id
const PK = 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a';
const EMOJI = '\u{1F3B5}';
const X = 'ERERERERERERERERERERERERERERERERERERERERERE';
const IK = 'IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiI';
const T = 'MzMzMzMzMzMzMzMzMzMzMw';
const V2 = `&pk=${X}&ik=${IK}&t=${T}`;

function describe(payload) {
  if (!payload) return '';
  switch (payload.kind) {
    case 'pair':
      return `pair v1 n=${JSON.stringify(payload.displayName)}`;
    case 'pairV2':
      return `pair v2 n=${JSON.stringify(payload.displayName)} t=${ios.hexString(payload.token)}`;
    default:
      return `org kid=${payload.keyId} l=${JSON.stringify(payload.label)}`;
  }
}

function iosView(raw) {
  const r = ios.handleScannedQRURI(raw, OWN);
  if (!r.ok) return { accepted: false, text: r.message };
  const suffix = r.outcome === 'start' || r.outcome === 'organizerKey' ? '' : ` (${r.outcome})`;
  return { accepted: true, text: describe(r.payload) + suffix };
}

function androidView(raw) {
  const r = android.importQrUri(raw, OWN);
  if (!r.ok) return { accepted: false, text: r.message };
  const suffix = r.outcome === 'start' || r.outcome === 'organizerKey' ? '' : ` (${r.outcome})`;
  return { accepted: true, text: describe(r.payload) + suffix };
}

const cases = [
  // --- what a normal user actually scans --------------------------------
  ['A-01', 'v2 QR from a friend (the shipped path)', `linkup://pair?v=2&id=${A}&n=Alex%21${V2}`],
  ['A-02', 'own v2 QR', `linkup://pair?v=2&id=${OWN}&n=Me${V2}`],
  ['A-03', 'old-build v1 QR', `linkup://pair?v=1&id=${A}&n=Alex%21`],
  ['A-04', 'own v1 QR', `linkup://pair?v=1&id=${OWN}&n=Me`],
  ['A-05', 'organizer QR', `linkup://org?v=1&kid=1&pk=${PK}&l=Main%20Stage`],

  // --- name / label whitespace and escaping -----------------------------
  ['B-01', 'raw space in n', `linkup://pair?v=1&id=${A}&n=Alex Doe`],
  ['B-02', 'raw plus in n', `linkup://pair?v=1&id=${A}&n=Alex+Doe`],
  ['B-03', 'encoded plus in n', `linkup://pair?v=1&id=${A}&n=Alex%2BDoe`],
  ['B-04', 'raw TAB in n', `linkup://pair?v=1&id=${A}&n=Alex\tBob`],
  ['B-05', 'raw newline in n', `linkup://pair?v=1&id=${A}&n=Alex\nBob`],
  ['B-06', 'encoded blank name', `linkup://pair?v=1&id=${A}&n=%20%20`],
  ['B-07', 'encoded ideographic space', `linkup://pair?v=1&id=${A}&n=%E3%80%80`],
  ['B-08', 'raw space in org label', `linkup://org?v=1&kid=1&pk=${PK}&l=Main Stage`],
  ['B-09', 'raw plus in org label', `linkup://org?v=1&kid=1&pk=${PK}&l=A+B`],
  ['B-10', 'blank org label', `linkup://org?v=1&kid=1&pk=${PK}&l=%20`],
  ['B-18', 'raw TAB in org label', `linkup://org?v=1&kid=1&pk=${PK}&l=Main\tStage`],
  ['B-19', 'raw newline in org label', `linkup://org?v=1&kid=1&pk=${PK}&l=Main\nStage`],
  ['B-11', 'raw astral char in n', `linkup://pair?v=1&id=${A}&n=${EMOJI}`],
  // The same inputs on the live v2 path: since both apps refuse every v1 QR outright
  // (keyless friend), a v1-branch codec difference no longer reaches the user. On v2 it does.
  ['B-04v2', 'raw TAB in n (v2)', `linkup://pair?v=2&id=${A}&n=Alex\tBob${V2}`],
  ['B-05v2', 'raw newline in n (v2)', `linkup://pair?v=2&id=${A}&n=Alex\nBob${V2}`],
  ['B-06v2', 'encoded blank name (v2)', `linkup://pair?v=2&id=${A}&n=%20%20${V2}`],
  ['B-07v2', 'encoded ideographic space (v2)', `linkup://pair?v=2&id=${A}&n=%E3%80%80${V2}`],
  ['B-11v2', 'raw astral char in n (v2)', `linkup://pair?v=2&id=${A}&n=${EMOJI}${V2}`],
  ['B-12v2', 'encoded astral char in n (v2)', `linkup://pair?v=2&id=${A}&n=${encodeURIComponent(EMOJI)}${V2}`],
  ['B-12', 'encoded astral char in n', `linkup://pair?v=1&id=${A}&n=${encodeURIComponent(EMOJI)}`],
  ['B-13', 'literal percent', `linkup://pair?v=1&id=${A}&n=100%25`],
  ['B-14', 'bad percent escape', `linkup://pair?v=1&id=${A}&n=Alex%2`],
  ['B-15', 'invalid UTF-8', `linkup://pair?v=1&id=${A}&n=%C0%AF`],
  ['B-16', 'name 32 bytes', `linkup://pair?v=1&id=${A}&n=${'x'.repeat(32)}`],
  ['B-17', 'name 33 bytes', `linkup://pair?v=1&id=${A}&n=${'x'.repeat(33)}`],

  // --- versions ---------------------------------------------------------
  ['C-01', 'v=2 without keys', `linkup://pair?v=2&id=${A}&n=Alex`],
  ['C-02', 'v=3', `linkup://pair?v=3&id=${A}&n=Alex`],
  ['C-03', 'v=01', `linkup://pair?v=01&id=${A}&n=Alex`],
  ['C-04', 'v missing', `linkup://pair?id=${A}&n=Alex`],
  ['C-05', 'V=1 uppercase key', `linkup://pair?V=1&id=${A}&n=Alex`],
  ['C-06', 'v=1 then v=2 (last wins)', `linkup://pair?v=1&v=2&id=${A}&n=Alex`],
  ['C-07', 'org v=2', `linkup://org?v=2&kid=1&pk=${PK}&l=Ops`],

  // --- v2 key material --------------------------------------------------
  ['D-01', 'v2 padded pk', `linkup://pair?v=2&id=${A}&n=Alex&pk=${X}%3D%3D&ik=${IK}&t=${T}`],
  ['D-02', 'v2 non-canonical pk', `linkup://pair?v=2&id=${A}&n=Alex&pk=${X.slice(0, 42)}F&ik=${IK}&t=${T}`],
  ['D-03', 'v2 missing ik', `linkup://pair?v=2&id=${A}&n=Alex&pk=${X}&t=${T}`],
  ['D-04', 'v2 missing t', `linkup://pair?v=2&id=${A}&n=Alex&pk=${X}&ik=${IK}`],
  ['D-05', 'v2 short t', `linkup://pair?v=2&id=${A}&n=Alex&pk=${X}&ik=${IK}&t=${T.slice(0, 21)}`],
  ['D-06', 'v2 pk with +/', `linkup://pair?v=2&id=${A}&n=Alex&pk=${X.slice(0, 42)}%2B&ik=${IK}&t=${T}`],

  // --- id validation ----------------------------------------------------
  ['E-01', 'uppercase id', `linkup://pair?v=1&id=${A.toUpperCase()}&n=Alex`],
  ['E-02', 'short id', 'linkup://pair?v=1&id=a1a1&n=Alex'],
  ['E-03', 'reserved zero id', 'linkup://pair?v=1&id=0000000000000000&n=Alex'],
  ['E-04', 'reserved broadcast id', 'linkup://pair?v=1&id=ffffffffffffffff&n=Alex'],
  ['E-05', 'missing id', 'linkup://pair?v=1&n=Alex'],
  ['E-06', 'missing n', `linkup://pair?v=1&id=${A}`],

  // --- URL shape --------------------------------------------------------
  ['F-01', 'trailing slash on host', `linkup://pair/?v=1&id=${A}&n=Alex`],
  ['F-02', 'no query at all', 'linkup://pair'],
  ['F-03', 'empty query', 'linkup://pair?'],
  ['F-04', 'trailing &', `linkup://pair?v=1&id=${A}&n=Alex&`],
  ['F-05', 'field without =', `linkup://pair?v=1&id=${A}&n=Alex&junk`],
  ['F-06', 'uppercase scheme', `LINKUP://pair?v=1&id=${A}&n=Alex`],
  ['F-07', 'single slash', `linkup:/pair?v=1&id=${A}&n=Alex`],
  ['F-08', 'unknown host', `linkup://friend?v=1&id=${A}&n=Alex`],
  ['F-09', 'raw & in n', `linkup://pair?v=1&id=${A}&n=A&B`],
  ['F-10', 'extra parameter ignored', `linkup://pair?v=1&id=${A}&n=Alex&extra=1`],
  ['F-11', 'duplicate n (last wins)', `linkup://pair?v=1&id=${A}&n=First&n=Second`],
  ['F-12', 'padded with newlines', `  \n\t linkup://pair?v=1&id=${A}&n=Alex%21 \n\n`],
];

const rows = [];
let divergences = 0;
for (const [id, label, uri] of cases) {
  const i = iosView(uri);
  const a = androidView(uri);
  // A verdict difference is a divergence; a refusal with different wording is cosmetic.
  const agree = i.accepted === a.accepted && (!i.accepted || i.text === a.text);
  const wording = i.accepted === a.accepted && !i.accepted && i.text !== a.text;
  if (!agree) divergences++;
  rows.push({ id, label, uri, i, a, agree, wording });
}

console.log('LinkUp §8 QR payload — iOS vs Android differential replay (revision R2, main@5f5b49a)');
console.log('iOS  : tools/qr-audit/ios_qr.mjs     ← ios/LinkUp/Protocol/IdentityCodec.swift:236-380, AppState.swift:3118-…');
console.log('Andr : tools/qr-audit/android_qr.mjs ← android/…/protocol/QrPayloadCodec.kt, QrScanPolicy.kt, LinkUpBleService.kt:2080-2100');
console.log('Reported at the app entry point, i.e. what happens after the string reaches the app.\n');
console.log('NOTE: transcription replay, not the compiled apps. Camera/Vision/UIKit/Bluetooth are out of scope.\n');

for (const r of rows) {
  console.log(`${r.agree ? 'AGREE  ' : 'DIVERGE'} ${r.id}  ${r.label}`);
  console.log(`        uri: ${JSON.stringify(r.uri)}`);
  console.log(`        iOS: ${r.i.accepted ? 'ACCEPT ' : 'REFUSE '} ${r.i.text}`);
  console.log(`        And: ${r.a.accepted ? 'ACCEPT ' : 'REFUSE '} ${r.a.text}${r.wording ? '   [wording differs - cosmetic]' : ''}`);
}

console.log(`\n${rows.length} inputs, ${divergences} divergent.`);

console.log('\n-- encode direction (each platform generating its own QR) ---------------');
const encodeCases = [
  ['G-01', 'v1 plain', 'Alex!', 'v1'],
  ['G-02', 'v1 trailing space', 'Alex ', 'v1'],
  ['G-03', 'v1 leading space', ' Alex', 'v1'],
  ['G-04', 'v1 internal double space', 'Alex  Doe', 'v1'],
  ['G-05', 'v1 40 ASCII bytes (over cap)', 'x'.repeat(40), 'v1'],
  ['G-06', 'v1 9 emoji = 36 bytes (over cap)', EMOJI.repeat(9), 'v1'],
  ['G-07', 'v1 name with %', '100% Alex', 'v1'],
  ['G-08', 'v1 name with & and =', 'A&B=C', 'v1'],
  ['G-09', 'v2 plain', 'Alex!', 'v2'],
  ['G-10', 'v2 trailing space', 'Alex ', 'v2'],
];
const idBytes = Uint8Array.from([0xa1, 0xa1, 0xa1, 0xa1, 0xa1, 0xa1, 0xa1, 0xa1]);
const xpk = Uint8Array.from({ length: 32 }, () => 0x11);
const ik = Uint8Array.from({ length: 32 }, () => 0x22);
const token = Uint8Array.from({ length: 16 }, () => 0x33);
let encDivergences = 0;
for (const [id, label, name, version] of encodeCases) {
  const iosUri = version === 'v1'
    ? ios.encodeURI({ kind: 'pair', userId: idBytes, displayName: name })
    : ios.encodeURI({ kind: 'pairV2', userId: idBytes, displayName: name, x25519PublicKey: xpk, ed25519PublicKey: ik, token });
  const androidUri = version === 'v1'
    ? android.encodeFriendPair(idBytes, name)
    : android.encodeFriendPairV2(idBytes, name, xpk, ik, token);
  const same = iosUri === androidUri;
  if (!same) encDivergences++;
  console.log(`${same ? 'AGREE  ' : 'DIVERGE'} ${id}  ${label}`);
  console.log(`        iOS: ${iosUri}`);
  console.log(`        And: ${androidUri}`);
}
console.log(`\n${encodeCases.length} encode inputs, ${encDivergences} divergent.`);
console.log(`\nTOTAL divergent inputs: ${divergences + encDivergences}`);
