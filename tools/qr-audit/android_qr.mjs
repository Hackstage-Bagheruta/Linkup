// Line-by-line executable transcription of the Android §8 QR codec, used only to
// differential-test the iOS codec against it on this Linux box.
//
// Source of truth (read-only, @ b6531f2):
//   android/app/src/main/java/org/linkup/app/protocol/QrPayloadCodec.kt (whole file, 168 lines)
//   android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt:275-297 importQrUri
//   android/app/src/main/java/org/linkup/app/ble/PeerSessionRegistry.kt:158-160 pairFriend
//
// THIS IS NOT KOTLIN. The test suite proves the transcription reproduces the
// expectations of the already-committed Kotlin tests
// (ProtocolEdgeCasesTest.kt:205-225,450-457, StrictnessAndWidgetStoreTest.kt:60-67).

const SCHEME = 'linkup://';
const HEX_LOWER = /^[0-9a-f]+$/;
const MIN_NAME_BYTES = 1; // IdentityCodec.MIN_NAME_BYTES
const MAX_NAME_BYTES = 32; // IdentityCodec.MAX_NAME_BYTES

const utf8Encoder = new TextEncoder();

/** Kotlin `Char.isWhitespace()` = Character.isWhitespace || Character.isSpaceChar. */
function kotlinIsWhitespace(ch) {
  return /[\s\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]/.test(ch);
}

/** Kotlin `String.trim()` — QrPayloadCodec.kt:57. */
export function kotlinTrim(s) {
  let start = 0;
  let end = s.length;
  while (start < end && kotlinIsWhitespace(s[start])) start++;
  while (end > start && kotlinIsWhitespace(s[end - 1])) end--;
  return s.slice(start, end);
}

/** Kotlin `String.isBlank()` — QrPayloadCodec.kt:95. */
function kotlinIsBlank(s) {
  for (const ch of s) if (!kotlinIsWhitespace(ch)) return false;
  return true;
}

function hexDigitValue(ch) {
  // java.lang.Character.digit(ch, 16)
  if (ch >= '0' && ch <= '9') return ch.charCodeAt(0) - 48;
  if (ch >= 'a' && ch <= 'f') return ch.charCodeAt(0) - 87;
  if (ch >= 'A' && ch <= 'F') return ch.charCodeAt(0) - 55;
  return -1;
}

function strictUtf8Decode(bytes) {
  // IdentityCodec.decodeStrictUtf8 -> null on ill-formed input.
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

function toLowerHex(bytes) {
  return toHex(bytes);
}

export function isValidUserId(bytes) {
  return (
    bytes.length === 8 &&
    !bytes.every((b) => b === 0x00) &&
    !bytes.every((b) => b === 0xff)
  );
}

/** QrPayloadCodec.kt:135-160 rfc3986Encode — space is %20, never '+'. */
export function rfc3986Encode(value) {
  const hex = '0123456789ABCDEF';
  let sb = '';
  for (const b of utf8Encoder.encode(value)) {
    const unreserved =
      (b >= 0x41 && b <= 0x5a) ||
      (b >= 0x61 && b <= 0x7a) ||
      (b >= 0x30 && b <= 0x39) ||
      b === 0x2d ||
      b === 0x2e ||
      b === 0x5f ||
      b === 0x7e;
    sb += unreserved ? String.fromCharCode(b) : '%' + hex[b >> 4] + hex[b & 0x0f];
  }
  return sb.toString();
}

/** QrPayloadCodec.kt:162-... rfc3986Decode.
 *  Faithful to Kotlin in two non-obvious ways:
 *   - the loop walks UTF-16 *code units*, so an astral char (emoji) arrives as two
 *     lone surrogates;
 *   - each non-'%' char is re-encoded with `ch.toString().toByteArray(UTF_8)`, and
 *     Java's CharsetEncoder replaces an unpaired surrogate with '?' (0x3F).
 *  So a *raw* non-BMP character in `n=` is silently corrupted to "??" on Android,
 *  while iOS (IdentityCodec.swift:294-316) passes the original UTF-8 bytes through. */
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
      if (cp >= 0xd800 && cp <= 0xdfff) {
        out.push(0x3f); // lone surrogate -> CharsetEncoder REPLACE with '?'
      } else {
        for (const b of utf8Encoder.encode(ch)) out.push(b);
      }
      i += 1;
    }
  }
  const bytes = Uint8Array.from(out);
  return strictUtf8Decode(bytes);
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

export function encodeFriendPair(userId, displayName) {
  if (!isValidUserId(userId)) throw new Error('Invalid user_id');
  const trimmed = truncateUtf8AtCodePoint(kotlinTrim(displayName)); // L36 `.trim()`
  if (trimmed.length === 0) throw new Error('Display name must not be empty');
  return `${SCHEME}pair?v=1&id=${toHex(userId)}&n=${rfc3986Encode(trimmed)}`;
}

export function encodeOrgKey(keyId, publicKey, label) {
  if (!(keyId >= 0 && keyId <= 255)) throw new Error('key_id out of u8 range');
  if (publicKey.length !== 32) throw new Error('Ed25519 pk must be 32 bytes');
  return `${SCHEME}org?v=1&kid=${keyId}&pk=${toLowerHex(publicKey)}&l=${rfc3986Encode(label)}`;
}

/** IdentityCodec.truncateUtf8AtCodePoint (Android side of the 32-byte cap). */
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

/** Kotlin `String.toIntOrNull()` (java.lang.Integer.parseInt semantics):
 *  optional single '+'/'-' sign, ASCII digits only, must fit in Int32. */
function toIntOrNull(s) {
  if (!/^[+-]?[0-9]+$/.test(s)) return null;
  const v = Number(s);
  if (!Number.isSafeInteger(v) || v < -2147483648 || v > 2147483647) return null;
  // Java Integer.parseInt("-0") == 0, while JS Number("-0") is -0.
  return v === 0 ? 0 : v;
}

export const Ok = (payload) => ({ ok: true, payload });
export const Err = (message) => ({ ok: false, message });

/** QrPayloadCodec.kt:56-100 parse. */
export function parse(uri) {
  const trimmed = kotlinTrim(uri); // L57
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
  if (version !== '1') return Err(`Unsupported QR version: v=${version}`);

  if (host === 'pair') return parsePair(params);
  if (host === 'org') return parseOrg(params);
  return Err(`Unknown linkup host: ${host}`);
}

function parsePair(params) {
  if (!params.has('id')) return Err("Missing 'id'");
  const idHex = params.get('id');
  if (!params.has('n')) return Err("Missing 'n'");
  const rawName = params.get('n');
  if (idHex.length !== 16 || !HEX_LOWER.test(idHex)) {
    return Err("Invalid 'id' (expected 16 lowercase hex chars)");
  }
  const userId = fromHex(idHex);
  if (!isValidUserId(userId)) return Err('Reserved user_id rejected');
  const name = rfc3986Decode(rawName);
  if (name === null) return Err("Invalid percent-encoding in 'n'");
  if (kotlinIsBlank(name)) return Err("Display name 'n' must not be empty"); // L95
  const nameBytes = utf8Encoder.encode(name);
  if (nameBytes.length < MIN_NAME_BYTES || nameBytes.length > MAX_NAME_BYTES) {
    return Err('Display name UTF-8 length must be 1..32 bytes');
  }
  return Ok({ kind: 'pair', userId, displayName: name });
}

function parseOrg(params) {
  if (!params.has('kid')) return Err("Missing 'kid'");
  if (!params.has('pk')) return Err("Missing 'pk'");
  if (!params.has('l')) return Err("Missing 'l'");
  const kidStr = params.get('kid');
  const pkHex = params.get('pk');
  const rawLabel = params.get('l');
  const kid = toIntOrNull(kidStr); // L108 — accepts a leading '+' / '-'
  if (kid === null || kid < 0 || kid > 255) return Err("Invalid 'kid' (expected decimal 0..255)");
  if (pkHex.length !== 64 || !HEX_LOWER.test(pkHex)) {
    return Err("Invalid 'pk' (expected 64 lowercase hex chars)");
  }
  const label = rfc3986Decode(rawLabel);
  if (label === null) return Err("Invalid percent-encoding in 'l'");
  if (kotlinIsBlank(label)) return Err("Organizer label 'l' must not be empty");
  return Ok({ kind: 'org', keyId: kid, publicKey: fromHex(pkHex), label });
}
