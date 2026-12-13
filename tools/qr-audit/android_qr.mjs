// Executable transcription of the Android §8 QR codec **as of main@5f5b49a** (v1.3, `v=2` pairing).
//
// Source of truth (read-only):
//   android/app/src/main/java/org/linkup/app/protocol/QrPayloadCodec.kt (whole file)
//   android/app/src/main/java/org/linkup/app/protocol/QrScanPolicy.kt   (own-QR / v1 refusal)
//   android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt:2080-2100 (importQrUri outcomes)
//
// History: revision R1 transcribed a v=1-only codec; fix/qr-pairing (e990254) added v=2
// (pk/ik/t) on both platforms and refused raw '+'/whitespace in 'n'. See
// docs/ops/QR-PAIRING-AUDIT-IOS.md §8.
//
// THIS IS NOT KOTLIN. Fidelity is checked against the committed Kotlin tests in
// qr-pairing.test.mjs, so a divergence it reports is a real divergence.

const SCHEME = 'linkup://';
const HEX_LOWER = /^[0-9a-f]+$/;
const B64URL_UNPADDED = /^[A-Za-z0-9_-]+$/;
const MIN_NAME_BYTES = 1;
const MAX_NAME_BYTES = 32;
const QR_TOKEN_SIZE = 16; // BleSpec.QR_TOKEN_SIZE

const utf8Encoder = new TextEncoder();

function kotlinIsWhitespace(ch) {
  return /[\s\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]/.test(ch);
}

export function kotlinTrim(s) {
  let start = 0;
  let end = s.length;
  while (start < end && kotlinIsWhitespace(s[start])) start++;
  while (end > start && kotlinIsWhitespace(s[end - 1])) end--;
  return s.slice(start, end);
}

function kotlinIsBlank(s) {
  for (const ch of s) if (!kotlinIsWhitespace(ch)) return false;
  return true;
}

function kotlinAnyWhitespace(s) {
  for (const ch of s) if (kotlinIsWhitespace(ch)) return true;
  return false;
}

function hexDigitValue(ch) {
  if (ch >= '0' && ch <= '9') return ch.charCodeAt(0) - 48;
  if (ch >= 'a' && ch <= 'f') return ch.charCodeAt(0) - 87;
  if (ch >= 'A' && ch <= 'F') return ch.charCodeAt(0) - 55;
  return -1;
}

function strictUtf8Decode(bytes) {
  try {
    return new TextDecoder('utf-8', { fatal: true }).decode(Uint8Array.from(bytes));
  } catch {
    return null;
  }
}

function fromHex(hex) {
  const out = [];
  for (let i = 0; i < hex.length; i += 2) out.push(parseInt(hex.slice(i, i + 2), 16));
  return Uint8Array.from(out);
}

export function toHex(bytes) {
  return [...bytes].map((b) => b.toString(16).padStart(2, '0')).join('');
}

export function isValidUserId(bytes) {
  return bytes.length === 8 && !bytes.every((b) => b === 0x00) && !bytes.every((b) => b === 0xff);
}

export function rfc3986Encode(value) {
  const hex = '0123456789ABCDEF';
  let sb = '';
  for (const b of utf8Encoder.encode(value)) {
    const unreserved =
      (b >= 0x41 && b <= 0x5a) || (b >= 0x61 && b <= 0x7a) || (b >= 0x30 && b <= 0x39) ||
      b === 0x2d || b === 0x2e || b === 0x5f || b === 0x7e;
    sb += unreserved ? String.fromCharCode(b) : '%' + hex[b >> 4] + hex[b & 0x0f];
  }
  return sb;
}

/** QrPayloadCodec.kt rfc3986Decode — walks UTF-16 code units and re-encodes each non-'%' char
 *  with `ch.toString().toByteArray(UTF_8)`, so a lone surrogate becomes '?' (0x3F). A raw
 *  astral character in `n` therefore decodes to "??" on Android but survives on iOS. */
export function rfc3986Decode(encoded) {
  const out = [];
  let i = 0;
  while (i < encoded.length) {
    const ch = encoded[i];
    if (ch === '%') {
      if (i + 2 >= encoded.length) return null;
      const hi = hexDigitValue(encoded[i + 1]);
      const lo = hexDigitValue(encoded[i + 2]);
      if (hi < 0 || lo < 0) return null;
      out.push((hi << 4) | lo);
      i += 3;
    } else {
      const cp = encoded.charCodeAt(i);
      if (cp >= 0xd800 && cp <= 0xdfff) out.push(0x3f);
      else for (const b of utf8Encoder.encode(ch)) out.push(b);
      i += 1;
    }
  }
  return strictUtf8Decode(Uint8Array.from(out));
}

function parseQuery(query) {
  const map = new Map();
  for (const part of query.split('&')) {
    if (part.length === 0) return null;
    const eq = part.indexOf('=');
    if (eq <= 0) return null;
    map.set(part.slice(0, eq), part.slice(eq + 1));
  }
  return map;
}

export function truncateUtf8AtCodePoint(s, maxBytes = MAX_NAME_BYTES) {
  let out = '';
  let n = 0;
  for (const ch of s) {
    const size = utf8Encoder.encode(ch).length;
    if (n + size > maxBytes) break;
    out += ch;
    n += size;
  }
  return out;
}

/** QrPayloadCodec.kt:62-68 encodeFriendPair (v1) — trims, unlike iOS encodeURI. */
export function encodeFriendPair(userId, displayName) {
  if (!isValidUserId(userId)) throw new Error('Invalid user_id');
  const trimmed = truncateUtf8AtCodePoint(kotlinTrim(displayName));
  if (trimmed.length === 0) throw new Error('Display name must not be empty');
  return `${SCHEME}pair?v=1&id=${toHex(userId)}&n=${rfc3986Encode(trimmed)}`;
}

/** QrPayloadCodec.kt:70-88 encodeFriendPairV2. */
export function encodeFriendPairV2(userId, displayName, x25519Pub32, ed25519Pub32, qrToken16) {
  if (!isValidUserId(userId)) throw new Error('Invalid user_id');
  if (x25519Pub32.length !== 32) throw new Error('X25519 pk must be 32 bytes');
  if (ed25519Pub32.length !== 32) throw new Error('Ed25519 ik must be 32 bytes');
  if (qrToken16.length !== QR_TOKEN_SIZE) throw new Error('QR token t must be 16 bytes');
  const trimmed = truncateUtf8AtCodePoint(kotlinTrim(displayName));
  if (trimmed.length === 0) throw new Error('Display name must not be empty');
  const b64 = (b) => Buffer.from(b).toString('base64url');
  return (
    `${SCHEME}pair?v=2&id=${toHex(userId)}&n=${rfc3986Encode(trimmed)}` +
    `&pk=${b64(x25519Pub32)}&ik=${b64(ed25519Pub32)}&t=${b64(qrToken16)}`
  );
}

export function encodeOrgKey(keyId, publicKey, label) {
  if (!(keyId >= 0 && keyId <= 255)) throw new Error('key_id out of u8 range');
  if (publicKey.length !== 32) throw new Error('Ed25519 pk must be 32 bytes');
  return `${SCHEME}org?v=1&kid=${keyId}&pk=${toHex(publicKey)}&l=${rfc3986Encode(label)}`;
}

function toIntOrNull(s) {
  if (!/^[+-]?[0-9]+$/.test(s)) return null;
  const v = Number(s);
  if (!Number.isSafeInteger(v) || v < -2147483648 || v > 2147483647) return null;
  return v === 0 ? 0 : v;
}

export const Ok = (payload) => ({ ok: true, payload });
export const Err = (message) => ({ ok: false, message });

/** QrPayloadCodec.kt:96-127 parse — pair v1|v2, org v1 only. */
export function parse(uri) {
  const trimmed = kotlinTrim(uri);
  if (!trimmed.startsWith(SCHEME)) return Err('Unsupported URI scheme (expected linkup://)');
  const rest = trimmed.slice(SCHEME.length);
  const qIdx = rest.indexOf('?');
  if (qIdx <= 0 || qIdx === rest.length - 1) return Err('Missing query parameters');
  const host = rest.slice(0, qIdx);
  const query = rest.slice(qIdx + 1);
  const params = parseQuery(query);
  if (params === null) return Err('Malformed query parameters');

  if (!params.has('v')) return Err("Missing version parameter 'v'");
  const version = params.get('v');

  if (host === 'pair') {
    if (version === '1') return parsePair(params, 1);
    if (version === '2') return parsePair(params, 2);
    return Err(`Unsupported QR version: v=${version}`);
  }
  if (host === 'org') {
    if (version !== '1') return Err(`Unsupported QR version: v=${version}`);
    return parseOrg(params);
  }
  return Err(`Unknown linkup host: ${host}`);
}

function parsePair(params, version) {
  if (!params.has('id')) return Err("Missing 'id'");
  if (!params.has('n')) return Err("Missing 'n'");
  const idHex = params.get('id');
  const rawName = params.get('n');
  // QrPayloadCodec.kt:133-135 — rejects a raw '+' AND any raw whitespace (iOS: only U+0020).
  if (rawName.includes('+') || kotlinAnyWhitespace(rawName)) {
    return Err("Raw '+' or whitespace not allowed in 'n'; use RFC 3986 %20/%2B");
  }
  if (idHex.length !== 16 || !HEX_LOWER.test(idHex)) {
    return Err("Invalid 'id' (expected 16 lowercase hex chars)");
  }
  const userId = fromHex(idHex);
  if (!isValidUserId(userId)) return Err('Reserved user_id rejected');
  const name = rfc3986Decode(rawName);
  if (name === null) return Err("Invalid percent-encoding in 'n'");
  if (kotlinIsBlank(name)) return Err("Display name 'n' must not be empty");
  const nameBytes = utf8Encoder.encode(name);
  if (nameBytes.length < MIN_NAME_BYTES || nameBytes.length > MAX_NAME_BYTES) {
    return Err('Display name UTF-8 length must be 1..32 bytes');
  }
  if (version === 1) return Ok({ kind: 'pair', userId, displayName: name });

  // v=2 payload (QrPayloadCodec.kt:155-176)
  for (const [key, label] of [['pk', 'pk'], ['ik', 'ik'], ['t', 't']]) {
    if (!params.has(key)) return Err(`Missing '${label}' in v=2 pairing QR`);
  }
  const pk = decodeStrictBase64Url(params.get('pk'), 43, 32);
  if (pk === null) return Err("Invalid 'pk' (expected 43-char unpadded base64url 32B X25519 key)");
  const ik = decodeStrictBase64Url(params.get('ik'), 43, 32);
  if (ik === null) return Err("Invalid 'ik' (expected 43-char unpadded base64url 32B Ed25519 key)");
  const token = decodeStrictBase64Url(params.get('t'), 22, QR_TOKEN_SIZE);
  if (token === null) return Err("Invalid 't' (expected 22-char unpadded base64url 16B QR token)");
  return Ok({
    kind: 'pairV2',
    userId,
    displayName: name,
    x25519PublicKey: pk,
    ed25519PublicKey: ik,
    token,
  });
}

function decodeStrictBase64Url(raw, expectedChars, expectedBytes) {
  if (raw.length !== expectedChars || !B64URL_UNPADDED.test(raw)) return null;
  let decoded;
  try {
    decoded = Buffer.from(raw, 'base64url');
  } catch {
    return null;
  }
  if (decoded.length !== expectedBytes) return null;
  if (Buffer.from(decoded).toString('base64url') !== raw) return null; // canonical re-encode
  return Uint8Array.from(decoded);
}

function parseOrg(params) {
  if (!params.has('kid')) return Err("Missing 'kid'");
  if (!params.has('pk')) return Err("Missing 'pk'");
  if (!params.has('l')) return Err("Missing 'l'");
  const kidStr = params.get('kid');
  const pkHex = params.get('pk');
  const rawLabel = params.get('l');
  if (rawLabel.includes('+') || kotlinAnyWhitespace(rawLabel)) {
    return Err("Raw '+' or whitespace not allowed in 'l'; use RFC 3986 %20/%2B");
  }
  const kid = toIntOrNull(kidStr);
  if (kid === null || kid < 0 || kid > 255) return Err("Invalid 'kid' (expected decimal 0..255)");
  if (pkHex.length !== 64 || !HEX_LOWER.test(pkHex)) {
    return Err("Invalid 'pk' (expected 64 lowercase hex chars)");
  }
  const label = rfc3986Decode(rawLabel);
  if (label === null) return Err("Invalid percent-encoding in 'l'");
  if (kotlinIsBlank(label)) return Err("Organizer label 'l' must not be empty");
  return Ok({ kind: 'org', keyId: kid, publicKey: fromHex(pkHex), label });
}

/** QrScanPolicy.kt / LinkUpBleService.kt:2080-2100 importQrUri: what the app does with a parse
 *  result. v1 QRs are refused (keyless friend), own QR is refused. */
export function importQrUri(uri, ownUserIdHex) {
  const parsed = parse(uri);
  if (!parsed.ok) return { ok: false, message: parsed.message };
  const p = parsed.payload;
  if (p.kind === 'pair') {
    const message =
      toHex(p.userId) === ownUserIdHex
        ? "That's your own LinkUp QR code."
        : 'Ask your friend to update LinkUp.';
    return { ok: false, message };
  }
  if (p.kind === 'pairV2') {
    if (toHex(p.userId) === ownUserIdHex) {
      return { ok: false, message: "That's your own LinkUp QR code." };
    }
    return { ok: true, outcome: 'start', payload: p };
  }
  return { ok: true, outcome: 'organizerKey', payload: p };
}
