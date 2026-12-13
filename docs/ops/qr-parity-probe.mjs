#!/usr/bin/env node
// QR-PAIRING-AUDIT-ANDROID — cross-platform payload parity probe.
//
// Purpose: the Android (Kotlin) and iOS (Swift) §8 QR codecs are separate
// implementations of the same spec. This probe is a line-faithful port of BOTH
// and diffs them over a corpus, so that a divergence is proven by execution
// rather than asserted by reading.
//
// Source of truth for the ports:
//   Android  android/app/src/main/java/org/linkup/app/protocol/QrPayloadCodec.kt
//            android/app/src/main/java/org/linkup/app/protocol/IdentityCodec.kt
//   iOS      ios/LinkUp/Protocol/IdentityCodec.swift   (QRPayload, rfc3986*)
//
// Run:  node docs/ops/qr-pairing-audit/qr_parity_probe.mjs
// Exit: 0 = no divergence, 1 = divergence found (CI-usable)

const SCHEME = 'linkup://';
const MAX_NAME_BYTES = 32;
const ID_SIZE = 8;

// ───────────────────────────── shared helpers ──────────────────────────────

const utf8 = (s) => Array.from(new TextEncoder().encode(s));

// RFC 3986 unreserved: ALPHA / DIGIT / "-" / "." / "_" / "~"
function isUnreserved(c) {
  return (
    (c >= 0x41 && c <= 0x5a) ||
    (c >= 0x61 && c <= 0x7a) ||
    (c >= 0x30 && c <= 0x39) ||
    c === 0x2d || c === 0x2e || c === 0x5f || c === 0x7e
  );
}

// Both platforms encode over UTF-8 bytes, %XX uppercase. Identical by construction.
function rfc3986Encode(s) {
  const HEX = '0123456789ABCDEF';
  let out = '';
  for (const b of utf8(s)) {
    if (isUnreserved(b)) out += String.fromCharCode(b);
    else out += '%' + HEX[b >> 4] + HEX[b & 0x0f];
  }
  return out;
}

const isZeroId = (hex) => /^0{16}$/.test(hex);
const isBroadcastId = (hex) => /^f{16}$/.test(hex);
const isValidUserId = (hex) => hex.length === 16 && !isZeroId(hex) && !isBroadcastId(hex);

// Kotlin String.trim(): strips chars whose Char.isWhitespace() is true.
// JS trim() is close enough for this corpus; documented as an assumption.
const ktTrim = (s) => s.trim();

// Kotlin Char.isBlank(): empty, or every char is whitespace.
const ktIsBlank = (s) => s.trim().length === 0;

// Reproduce java String.toByteArray(UTF_8) applied to ONE UTF-16 code unit
// (this is exactly what QrPayloadCodec.rfc3986Decode does for non-'%' chars).
// An *unpaired* surrogate encodes to the encoder's replacement byte 0x3F ('?').
function javaCharToUtf8Bytes(codeUnit) {
  if (codeUnit >= 0xd800 && codeUnit <= 0xdbff) return [0x3f]; // lone high surrogate
  if (codeUnit >= 0xdc00 && codeUnit <= 0xdfff) return [0x3f]; // lone low surrogate
  return utf8(String.fromCharCode(codeUnit));
}

// ───────────────────────────────── Android port ────────────────────────────

// IdentityCodec.truncateUtf8AtCodePoint
function ktTruncateAtCodePoint(name, maxBytes = MAX_NAME_BYTES) {
  const full = utf8(name);
  if (full.length <= maxBytes) return name;
  let out = '';
  let used = 0;
  let i = 0;
  while (i < name.length) {
    const cp = name.codePointAt(i);
    const charCount = cp > 0xffff ? 2 : 1;
    const cpBytes = utf8(String.fromCodePoint(cp)).length;
    if (used + cpBytes > maxBytes) break;
    out += String.fromCodePoint(cp);
    used += cpBytes;
    i += charCount;
  }
  return out;
}

// QrPayloadCodec.rfc3986Decode — iterates UTF-16 code units, as the Kotlin does.
function ktRfc3986Decode(encoded) {
  const out = [];
  let i = 0;
  while (i < encoded.length) {
    const ch = encoded.charCodeAt(i);
    if (ch === 0x25 /* '%' */) {
      if (i + 2 >= encoded.length) return null;
      const hi = parseInt(encoded[i + 1], 16);
      const lo = parseInt(encoded[i + 2], 16);
      if (Number.isNaN(hi) || Number.isNaN(lo)) return null;
      out.push((hi << 4) | lo);
      i += 3;
    } else {
      out.push(...javaCharToUtf8Bytes(ch));
      i += 1;
    }
  }
  // IdentityCodec.decodeStrictUtf8 — CodingErrorAction.REPORT
  try {
    return new TextDecoder('utf-8', { fatal: true }).decode(new Uint8Array(out));
  } catch {
    return null;
  }
}

function ktParseQuery(query) {
  const map = new Map();
  for (const part of query.split('&')) {
    if (part.length === 0) return null;
    const eq = part.indexOf('=');
    if (eq <= 0) return null;
    map.set(part.slice(0, eq), part.slice(eq + 1));
  }
  return map;
}

function androidParse(uri) {
  const err = (m) => ({ ok: false, message: m });
  const trimmed = ktTrim(uri);
  if (!trimmed.startsWith(SCHEME)) return err('Unsupported URI scheme (expected linkup://)');
  const rest = trimmed.slice(SCHEME.length);
  const qIdx = rest.indexOf('?');
  if (qIdx <= 0 || qIdx === rest.length - 1) return err('Missing query parameters');
  const host = rest.slice(0, qIdx);
  const query = rest.slice(qIdx + 1);
  const params = ktParseQuery(query);
  if (params === null) return err('Malformed query parameters');
  const version = params.get('v');
  if (version === undefined) return err("Missing version parameter 'v'");
  if (version !== '1') return err(`Unsupported QR version: v=${version}`);

  if (host === 'pair') {
    const idHex = params.get('id');
    if (idHex === undefined) return err("Missing 'id'");
    const rawName = params.get('n');
    if (rawName === undefined) return err("Missing 'n'");
    if (idHex.length !== 16 || !/^[0-9a-f]+$/.test(idHex))
      return err("Invalid 'id' (expected 16 lowercase hex chars)");
    if (!isValidUserId(idHex)) return err('Reserved user_id rejected');
    const name = ktRfc3986Decode(rawName);
    if (name === null) return err("Invalid percent-encoding in 'n'");
    if (ktIsBlank(name)) return err("Display name 'n' must not be empty");
    const nb = utf8(name).length;
    if (nb < 1 || nb > MAX_NAME_BYTES) return err('Display name UTF-8 length must be 1..32 bytes');
    return { ok: true, payload: { kind: 'pair', userId: idHex, displayName: name } };
  }
  if (host === 'org') {
    const kidStr = params.get('kid');
    if (kidStr === undefined) return err("Missing 'kid'");
    const pkHex = params.get('pk');
    if (pkHex === undefined) return err("Missing 'pk'");
    const rawLabel = params.get('l');
    if (rawLabel === undefined) return err("Missing 'l'");
    // Kotlin String.toIntOrNull(): accepts optional leading '+' or '-'.
    const kid = /^[+-]?\d+$/.test(kidStr) ? parseInt(kidStr, 10) : null;
    if (kid === null || kid < 0 || kid > 255)
      return err("Invalid 'kid' (expected decimal 0..255)");
    if (pkHex.length !== 64 || !/^[0-9a-f]+$/.test(pkHex))
      return err("Invalid 'pk' (expected 64 lowercase hex chars)");
    const label = ktRfc3986Decode(rawLabel);
    if (label === null) return err("Invalid percent-encoding in 'l'");
    if (ktIsBlank(label)) return err("Organizer label 'l' must not be empty");
    return { ok: true, payload: { kind: 'org', keyId: kid, publicKey: pkHex, label } };
  }
  return err(`Unknown linkup host: ${host}`);
}

function androidEncodePair(userIdHex, displayName) {
  if (!isValidUserId(userIdHex)) throw new Error('Invalid user_id');
  const trimmed = ktTruncateAtCodePoint(ktTrim(displayName));
  if (trimmed.length === 0) throw new Error('Display name must not be empty');
  return `${SCHEME}pair?v=1&id=${userIdHex}&n=${rfc3986Encode(trimmed)}`;
}

// ─────────────────────────────────── iOS port ──────────────────────────────

// PeerIdentity.truncateDisplayName — Unicode *scalars*; no trim.
function iosTruncate(name, maxBytes = MAX_NAME_BYTES) {
  let out = '';
  let byteCount = 0;
  for (const ch of name) {
    const sb = utf8(ch).length;
    if (byteCount + sb > maxBytes) break;
    out += ch;
    byteCount += sb;
  }
  return out;
}

// QRPayload.rfc3986PercentDecode — iterates UTF-8 *bytes*, appends them raw.
function iosRfc3986Decode(s) {
  const bytes = utf8(s);
  const out = [];
  let i = 0;
  while (i < bytes.length) {
    const b = bytes[i];
    if (b === 0x25) {
      if (!(i + 2 < bytes.length)) return null;
      const hi = hexVal(bytes[i + 1]);
      const lo = hexVal(bytes[i + 2]);
      if (hi === null || lo === null) return null;
      out.push((hi << 4) | lo);
      i += 3;
    } else {
      out.push(b);
      i += 1;
    }
  }
  try {
    return new TextDecoder('utf-8', { fatal: true }).decode(new Uint8Array(out));
  } catch {
    return null;
  }
}

function hexVal(a) {
  if (a >= 48 && a <= 57) return a - 48;
  if (a >= 65 && a <= 70) return a - 65 + 10;
  if (a >= 97 && a <= 102) return a - 97 + 10;
  return null;
}

function iosParseQuery(rawQuery) {
  if (rawQuery.length === 0) return null;
  const params = new Map();
  for (const part of rawQuery.split('&')) {
    const eqIdx = part.indexOf('=');
    if (eqIdx < 0) return null;
    const key = part.slice(0, eqIdx);
    if (key.length === 0) return null;
    params.set(key, part.slice(eqIdx + 1));
  }
  return params;
}

function iosParse(uri) {
  const err = (m) => ({ ok: false, message: m });
  // NOTE: decodeURI does NOT trim; AppState.swift:434 trims before calling it.
  const rangeIdx = uri.indexOf('://');
  if (rangeIdx < 0) return err('invalidURI');
  const scheme = uri.slice(0, rangeIdx);
  if (scheme !== 'linkup') return err(`unsupportedScheme(${scheme})`);
  const remainder = uri.slice(rangeIdx + 3);
  const queryIdx = remainder.indexOf('?');
  if (queryIdx < 0) return err('invalidURI');
  const host = remainder.slice(0, queryIdx);
  const rawQuery = remainder.slice(queryIdx + 1);
  const params = iosParseQuery(rawQuery);
  if (params === null) return err('invalidURI');
  const version = params.get('v');
  if (version === undefined) return err('missingParameter(v)');
  if (version !== '1') return err(`unsupportedVersion(${version})`);

  if (host === 'pair') {
    const idHex = params.get('id');
    if (idHex === undefined) return err('missingParameter(id)');
    if (!(idHex.length === 16 && idHex === idHex.toLowerCase() && /^[0-9a-f]{16}$/.test(idHex)))
      return err('invalidParameter(id)');
    if (!isValidUserId(idHex)) return err('invalidParameter(id)');
    const rawName = params.get('n');
    if (rawName === undefined) return err('missingParameter(n)');
    const decodedName = iosRfc3986Decode(rawName);
    if (decodedName === null || decodedName.length === 0 || utf8(decodedName).length > MAX_NAME_BYTES)
      return err('invalidParameter(n)');
    return { ok: true, payload: { kind: 'pair', userId: idHex, displayName: decodedName } };
  }
  if (host === 'org') {
    const kidStr = params.get('kid');
    if (kidStr === undefined) return err('missingParameter(kid)');
    // iOS: every byte must be an ASCII digit — no sign, no leading '+'.
    if (kidStr.length === 0 || !/^[0-9]+$/.test(kidStr)) return err('invalidParameter(kid)');
    const kid = parseInt(kidStr, 10);
    if (kid < 0 || kid > 255) return err('invalidParameter(kid)');
    const pkHex = params.get('pk');
    if (pkHex === undefined) return err('missingParameter(pk)');
    if (!(pkHex.length === 64 && pkHex === pkHex.toLowerCase() && /^[0-9a-f]{64}$/.test(pkHex)))
      return err('invalidParameter(pk)');
    const rawLabel = params.get('l');
    if (rawLabel === undefined) return err('missingParameter(l)');
    const label = iosRfc3986Decode(rawLabel);
    if (label === null || label.length === 0) return err('invalidParameter(l)');
    return { ok: true, payload: { kind: 'org', keyId: kid, publicKey: pkHex, label } };
  }
  return err(`unsupportedHost(${host})`);
}

function iosEncodePair(userIdHex, displayName) {
  const truncated = iosTruncate(displayName); // NO trim — mirrors Swift
  return `${SCHEME}pair?v=1&id=${userIdHex}&n=${rfc3986Encode(truncated)}`;
}

// ──────────────────────────────── reporting ────────────────────────────────

let failures = 0;
const section = (t) => console.log(`\n=== ${t} ===`);
const show = (label, v) => console.log(`  ${label}: ${JSON.stringify(v)}`);

const ID_A = 'a1a1a1a1a1a1a1a1';
const ID_B = 'b2b2b2b2b2b2b2b2';

// ─────────────────── canonical §8 vector set (fixtures/qr-v1.json) ─────────
// fixtures/ carries ble-v1.json and widget-seed.json but NO QR payload vectors,
// so §8 is only pinned by unit tests written twice (Kotlin + Swift). These
// vectors close that gap; `--check` is the machine-checkable gate.

const VECTOR_NAMES = [
  ['plain', 'Alex'],
  ['space-bang-f2-01', 'Alex Doe!'],
  ['multibyte-utf8-f2-01', 'Ana Ștefan'],
  ['ampersand', "O'Brien & Co"],
  ['literal-plus-not-space', 'a+b'],
  ['literal-percent', '100%'],
  ['astral-emoji', '🚀 Rave'],
  ['max-32-bytes', 'x'.repeat(32)],
  ['truncate-from-33-bytes', 'x'.repeat(33)],
];

function buildFixtureDoc() {
  const vectors = VECTOR_NAMES.map(([id, displayName]) => {
    const uri = androidEncodePair(ID_A, displayName);
    const a = androidParse(uri);
    const i = iosParse(uri);
    if (!a.ok) throw new Error(`vector ${id}: android cannot re-parse its own URI`);
    const agree =
      i.ok && JSON.stringify(a.payload) === JSON.stringify(i.payload);
    return {
      id,
      display_name_input: displayName,
      uri,
      expected_user_id_hex: ID_A,
      expected_display_name: a.payload.displayName,
      android_parses: a.ok,
      ios_parses: i.ok,
      platforms_agree: agree,
    };
  });
  return {
    spec: 'docs/SPEC.md §8 (QR payloads)',
    note:
      'Generated by docs/ops/qr-parity-probe.mjs --emit-fixtures. Do not hand-edit; ' +
      'run --check to verify, matching the fixtures/generate.py --check convention.',
    user_id_hex: ID_A,
    vectors,
  };
}

const FIXTURE_PATH = new URL('../../fixtures/qr-v1.json', import.meta.url);

const mode = process.argv[2];
if (mode === '--emit-fixtures' || mode === '--check') {
  const { writeFileSync, readFileSync } = await import('node:fs');
  const doc = buildFixtureDoc();
  const text = JSON.stringify(doc, null, 2) + '\n';
  if (mode === '--emit-fixtures') {
    writeFileSync(FIXTURE_PATH, text);
    console.log(`wrote fixtures/qr-v1.json (${doc.vectors.length} vectors)`);
    process.exit(0);
  }
  const onDisk = readFileSync(FIXTURE_PATH, 'utf8');
  if (onDisk === text) {
    console.log(`fixtures/qr-v1.json OK (${doc.vectors.length} vectors, byte-identical)`);
    process.exit(0);
  }
  console.error('fixtures/qr-v1.json DRIFTED from the §8 codecs');
  console.error('--- on disk ---');
  console.error(onDisk);
  console.error('--- regenerated ---');
  console.error(text);
  process.exit(1);
}

// 1 ── SPEC §8.1 / TEST_MATRIX F2-01 golden vectors -------------------------
section('1. SPEC §8.1 / F2-01 golden vectors');
{
  // SPEC.md:237 example
  const spec = 'linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%21';
  show('spec example parses on Android', androidParse(spec));
  show('spec example parses on iOS    ', iosParse(spec));

  // F2-01 step 1: "Alex Doe!" must encode with %20 and %21
  const a = androidEncodePair(ID_A, 'Alex Doe!');
  const i = iosEncodePair(ID_A, 'Alex Doe!');
  const expect = 'linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%20Doe%21';
  console.log(`  Android encode("Alex Doe!") = ${a}`);
  console.log(`  iOS     encode("Alex Doe!") = ${i}`);
  console.log(`  F2-01 expected              = ${expect}`);
  console.log(`  ANDROID MATCHES §8 EXPECTATION: ${a === expect}`);
  console.log(`  IOS     MATCHES §8 EXPECTATION: ${i === expect}`);
  if (a !== expect) failures++;

  // F2-01 step 1b: "Ana Ștefan" (multi-byte UTF-8)
  const a2 = androidEncodePair(ID_B, 'Ana Ștefan');
  const i2 = iosEncodePair(ID_B, 'Ana Ștefan');
  console.log(`  Android encode("Ana Ștefan") = ${a2}`);
  console.log(`  iOS     encode("Ana Ștefan") = ${i2}`);
  console.log(`  IDENTICAL: ${a2 === i2}`);
  if (a2 !== i2) failures++;
  show('Android parses its own', androidParse(a2));
  show('iOS     parses Android s', iosParse(a2));
}

// 2 ── round-trip + cross-parse matrix over a realistic corpus --------------
section('2. Round-trip + cross-platform parse matrix');
const NAMES = [
  'Alex Doe!',          // F2-01: space + bang
  'Ana Ștefan',         // F2-01: multi-byte UTF-8 (U+0218)
  'Alex',               // trivial
  'Main Stage',         // space
  "O'Brien & Co",       // apostrophe + ampersand (query separator!)
  'a+b',                // literal plus (must NOT become space)
  '100%',               // literal percent
  'x'.repeat(32),       // exactly MAX_NAME_BYTES
  'x'.repeat(33),       // 1 over -> must truncate to 32
  '日本語の名前',          // 3-byte runes
  '🚀 Rave',            // 4-byte astral rune + space
  '  padded  ',         // leading/trailing spaces (trim asymmetry)
  '   ',                // whitespace-only
  '',
  'tab\tname',          // control char
  'Ünïcødé',
];

console.log(`  ${'name'.padEnd(16)} ${'A->A'.padEnd(5)} ${'i->i'.padEnd(5)} ${'A->i'.padEnd(5)} ${'i->A'.padEnd(5)} ${'uri=='.padEnd(5)}`);
for (const name of NAMES) {
  let aUri = null, iUri = null, aErr = null, iErr = null;
  try { aUri = androidEncodePair(ID_A, name); } catch (e) { aErr = e.message; }
  try { iUri = iosEncodePair(ID_A, name); } catch (e) { iErr = e.message; }

  // "enc" = the platform's own encoder refused to produce a URI at all.
  const aToA = aUri === null ? 'enc!' : (androidParse(aUri).ok ? 'ok' : 'REJ');
  const iToI = iUri === null ? 'enc!' : (iosParse(iUri).ok ? 'ok' : 'REJ');
  // The real question: can each platform parse what the OTHER one emitted?
  const aToI = aUri === null ? '-' : (iosParse(aUri).ok ? 'ok' : 'REJ');
  const iToA = iUri === null ? '-' : (androidParse(iUri).ok ? 'ok' : 'REJ');
  const same = aUri === iUri ? 'yes' : 'NO';

  const label = name === '' ? '<empty>' : name === '   ' ? '<3 spaces>' : JSON.stringify(name).slice(1, -1);
  console.log(`  ${label.slice(0, 16).padEnd(16)} ${aToA.padEnd(5)} ${iToI.padEnd(5)} ${aToI.padEnd(5)} ${iToA.padEnd(5)} ${same.padEnd(5)}`);
  if (same === 'NO') { show('    android', aUri); show('    ios    ', iUri); }
  // Only a genuine CROSS-platform failure counts: other side emitted it, this side refuses.
  if (aToI === 'REJ' || iToA === 'REJ') {
    failures++;
    show('    !! CROSS-PLATFORM REJECT  android-uri', aUri);
    show('    !! CROSS-PLATFORM REJECT  ios-uri    ', iUri);
    show('    ios verdict on android uri', aUri ? iosParse(aUri) : null);
    show('    android verdict on ios uri', iUri ? androidParse(iUri) : null);
  }
  // A platform that cannot re-parse its OWN output is also a defect.
  if (aToA === 'REJ' || iToI === 'REJ') {
    failures++;
    console.log(`    !! SELF ROUND-TRIP FAILURE (aToA=${aToA} iToI=${iToI})`);
  }
}

// 3 ── adversarial URIs: where the two decoders disagree -------------------
section('3. Adversarial URI divergence hunt');
const ADVERSARIAL = [
  ['trailing slash in host',      `linkup://pair/?v=1&id=${ID_A}&n=Alex`],
  ['trailing slash after query',  `linkup://pair?v=1&id=${ID_A}&n=Alex/`],
  ['uppercase hex id',            `linkup://pair?v=1&id=${ID_A.toUpperCase()}&n=Alex`],
  ['short id',                    `linkup://pair?v=1&id=a1a1&n=Alex`],
  ['reserved id all-zero',        `linkup://pair?v=1&id=0000000000000000&n=Alex`],
  ['reserved id all-ff',          `linkup://pair?v=1&id=ffffffffffffffff&n=Alex`],
  ['v=2',                         `linkup://pair?v=2&id=${ID_A}&n=Alex`],
  ['missing v',                   `linkup://pair?id=${ID_A}&n=Alex`],
  ['space as + (classic bug)',    `linkup://pair?v=1&id=${ID_A}&n=Alex+Doe`],
  ['whitespace-only name %20%20', `linkup://pair?v=1&id=${ID_A}&n=%20%20`],
  ['raw (unencoded) BMP name',    `linkup://pair?v=1&id=${ID_A}&n=AnaȘtefan`],
  ['raw (unencoded) emoji name',  `linkup://pair?v=1&id=${ID_A}&n=🚀Rave`],
  ['double-encoded space %2520',  `linkup://pair?v=1&id=${ID_A}&n=Alex%2520Doe`],
  ['lowercase %2f escape',        `linkup://pair?v=1&id=${ID_A}&n=a%2fb`],
  ['truncated escape at end',     `linkup://pair?v=1&id=${ID_A}&n=Alex%2`],
  ['bad hex escape',              `linkup://pair?v=1&id=${ID_A}&n=Alex%zz`],
  ['trailing ampersand',          `linkup://pair?v=1&id=${ID_A}&n=Alex&`],
  ['param without =',             `linkup://pair?v=1&id=${ID_A}&n`],
  ['leading space in whole uri',  `  linkup://pair?v=1&id=${ID_A}&n=Alex`],
  ['CRLF suffix (paste)',         `linkup://pair?v=1&id=${ID_A}&n=Alex\r\n`],
  ['scheme uppercase',            `LINKUP://pair?v=1&id=${ID_A}&n=Alex`],
  ['org kid with +',              `linkup://org?v=1&kid=+5&pk=${'ab'.repeat(32)}&l=x`],
  ['org kid with -0',             `linkup://org?v=1&kid=-0&pk=${'ab'.repeat(32)}&l=x`],
  ['org kid 007',                 `linkup://org?v=1&kid=007&pk=${'ab'.repeat(32)}&l=x`],
  ['org whitespace label',        `linkup://org?v=1&kid=1&pk=${'ab'.repeat(32)}&l=%20`],
];
let divergences = 0;
for (const [label, uri] of ADVERSARIAL) {
  const a = androidParse(uri);
  const i = iosParse(uri);
  const sameOk = a.ok === i.ok;
  const marker = sameOk ? 'same-verdict' : '*** DIVERGENT ***';
  console.log(`\n  [${marker}] ${label}`);
  console.log(`    uri      ${JSON.stringify(uri)}`);
  console.log(`    android  ${a.ok ? 'ACCEPT ' + JSON.stringify(a.payload.displayName ?? a.payload.label) : 'REJECT ' + a.message}`);
  console.log(`    ios      ${i.ok ? 'ACCEPT ' + JSON.stringify(i.payload.displayName ?? i.payload.label) : 'REJECT ' + i.message}`);
  if (!sameOk) { divergences++; failures++; }
  if (a.ok && i.ok) {
    const av = JSON.stringify(a.payload);
    const iv = JSON.stringify(i.payload);
    if (av !== iv) {
      console.log(`    *** VALUE DIVERGENCE ***`);
      console.log(`      android payload ${av}`);
      console.log(`      ios     payload ${iv}`);
      divergences++; failures++;
    }
  }
}

// 4 ── the astral-plane decode bug, isolated -------------------------------
section('4. Isolated: raw (unencoded) astral rune in n=');
{
  const raw = `linkup://pair?v=1&id=${ID_A}&n=🚀`;
  const a = androidParse(raw);
  const i = iosParse(raw);
  console.log(`  uri      ${raw}`);
  console.log(`  android  ${a.ok ? JSON.stringify(a.payload.displayName) : 'REJECT ' + a.message}`);
  console.log(`  ios      ${i.ok ? JSON.stringify(i.payload.displayName) : 'REJECT ' + i.message}`);
  const aBytes = a.ok ? utf8(a.payload.displayName) : [];
  const iBytes = i.ok ? utf8(i.payload.displayName) : [];
  console.log(`  android bytes ${aBytes.map((b) => b.toString(16).padStart(2, '0')).join(' ')}`);
  console.log(`  ios     bytes ${iBytes.map((b) => b.toString(16).padStart(2, '0')).join(' ')}`);
  console.log(`  BYTE-IDENTICAL: ${aBytes.join(',') === iBytes.join(',')}`);
  if (aBytes.join(',') !== iBytes.join(',')) { divergences++; failures++; }
}

console.log(`\n──────────────────────────────────────────────`);
console.log(`divergences: ${divergences}   failing assertions: ${failures}`);
console.log(`──────────────────────────────────────────────`);
process.exit(failures === 0 ? 0 : 1);
