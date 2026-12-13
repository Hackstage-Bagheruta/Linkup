// Line-by-line executable transcription of the iOS §8 QR codec.
//
// Source of truth (read-only, @ b6531f2):
//   ios/LinkUp/Protocol/IdentityCodec.swift  — QRPayload (L168-L360), PeerIdentity.truncateDisplayName (L93-L110)
//   ios/LinkUp/Protocol/BLEConstants.swift   — userIdLength=8 (L21), maxDisplayNameBytes=32 (L26)
//   ios/LinkUp/AppState.swift                — handleURIString (L428-L452), addOrUpdateFriend (L474-L482)
//
// THIS IS NOT THE SWIFT BINARY. It is a transcription used to obtain *executable*
// evidence on a Linux box that has no swiftc/xcodebuild (see docs/ops/QR-PAIRING-AUDIT-IOS.md §0).
// Every branch below cites the Swift line it mirrors; the test suite
// (qr-pairing.test.mjs) proves the transcription reproduces the expectations of the
// already-committed Swift test ios/LinkUpTests/BLEFixturesTests.swift:126-150.

const MAX_DISPLAY_NAME_BYTES = 32; // BLEConstants.swift:26

// ---- Swift helpers -------------------------------------------------------

const utf8Encoder = new TextEncoder();

/** Swift `String.count` is grapheme-based; for the ASCII hex/kid checks in play a
 *  code-point count is equivalent, and for astral input it is *closer* to Swift than
 *  JS .length. IdentityCodec.swift:224 uses `idHex.count`, :248 uses `pkHex.count`. */
function swiftCharCount(s) {
  return [...s].length;
}

/** IdentityCodec.swift:37-44 hexNibble — ASCII hex only, both cases. */
function hexNibble(ascii) {
  if (ascii >= 48 && ascii <= 57) return ascii - 48;
  if (ascii >= 65 && ascii <= 70) return ascii - 65 + 10;
  if (ascii >= 97 && ascii <= 102) return ascii - 97 + 10;
  return null;
}

/** IdentityCodec.swift:7-23 `Data(hexString:)` — nil on odd length or non-ASCII-hex. */
export function dataFromHexString(s) {
  const bytes = utf8Encoder.encode(s); // Swift iterates .utf8
  if (bytes.length % 2 !== 0) return null;
  const out = [];
  for (let i = 0; i < bytes.length; i += 2) {
    const hi = hexNibble(bytes[i]);
    const lo = hexNibble(bytes[i + 1]);
    if (hi === null || lo === null) return null;
    out.push((hi << 4) | lo);
  }
  return Uint8Array.from(out);
}

/** IdentityCodec.swift:26-35 hexString — always lowercase. */
export function hexString(bytes) {
  return [...bytes].map((b) => b.toString(16).padStart(2, '0')).join('');
}

/** IdentityCodec.swift:73-77 isValidUserId — 8 bytes, never all-00, never all-FF. */
export function isValidUserId(bytes) {
  if (bytes.length !== 8) return false;
  if (bytes.every((b) => b === 0x00)) return false;
  if (bytes.every((b) => b === 0xff)) return false;
  return true;
}

/** IdentityCodec.swift:92-110 truncateDisplayName — cut at a Unicode-scalar boundary
 *  so the result is <= maxBytes UTF-8 bytes. */
export function truncateDisplayName(name, maxBytes = MAX_DISPLAY_NAME_BYTES) {
  if (maxBytes <= 0) return '';
  let out = '';
  let byteCount = 0;
  for (const ch of name) {
    const n = utf8Encoder.encode(ch).length;
    if (byteCount + n > maxBytes) break;
    out += ch;
    byteCount += n;
  }
  return out;
}

/** IdentityCodec.swift:337-350 isRFC3986Unreserved. */
function isUnreserved(byte) {
  return (
    (byte >= 0x41 && byte <= 0x5a) || // A-Z
    (byte >= 0x61 && byte <= 0x7a) || // a-z
    (byte >= 0x30 && byte <= 0x39) || // 0-9
    byte === 0x2d || // '-'
    byte === 0x2e || // '.'
    byte === 0x5f || // '_'
    byte === 0x7e // '~'
  );
}

/** IdentityCodec.swift:277-291 rfc3986PercentEncode — uppercase %XX, space is %20. */
export function rfc3986PercentEncode(s) {
  const hex = '0123456789ABCDEF';
  let out = '';
  for (const byte of utf8Encoder.encode(s)) {
    if (isUnreserved(byte)) out += String.fromCharCode(byte);
    else out += '%' + hex[byte >> 4] + hex[byte & 0x0f];
  }
  return out;
}

/** IdentityCodec.swift:294-316 rfc3986PercentDecode — strict `%XX`, '+' is literal
 *  '+' (never space), and the decoded bytes must be valid UTF-8 (L315 returns nil). */
export function rfc3986PercentDecode(s) {
  const bytes = utf8Encoder.encode(s);
  const decoded = [];
  let i = 0;
  while (i < bytes.length) {
    const b = bytes[i];
    if (b === 0x25) {
      if (!(i + 2 < bytes.length)) return null;
      const hi = hexNibble(bytes[i + 1]);
      const lo = hexNibble(bytes[i + 2]);
      if (hi === null || lo === null) return null;
      decoded.push((hi << 4) | lo);
      i += 3;
    } else {
      decoded.push(b);
      i += 1;
    }
  }
  return strictUtf8Decode(Uint8Array.from(decoded));
}

/** Swift `String(bytes:encoding:.utf8)` -> nil for ill-formed sequences (IdentityCodec.swift:315). */
function strictUtf8Decode(bytes) {
  try {
    return new TextDecoder('utf-8', { fatal: true }).decode(bytes);
  } catch {
    return null;
  }
}

// ---- QRPayload (IdentityCodec.swift:168-360) -----------------------------

export class QRPayloadError extends Error {
  constructor(kind, detail) {
    super(`${kind}${detail === undefined ? '' : `(${detail})`}`);
    this.kind = kind; // invalidURI | unsupportedScheme | unsupportedHost | unsupportedVersion | missingParameter | invalidParameter
    this.detail = detail;
  }
}

/** IdentityCodec.swift:318-335 parseQueryParameters — non-empty, every part needs a
 *  '=', key non-empty, later duplicates overwrite earlier ones, and the value may
 *  itself contain '=' / be empty. */
function parseQueryParameters(rawQuery) {
  if (rawQuery.length === 0) throw new QRPayloadError('invalidURI');
  const params = new Map();
  for (const part of rawQuery.split('&')) {
    const eqIdx = part.indexOf('=');
    if (eqIdx < 0) throw new QRPayloadError('invalidURI');
    const key = part.slice(0, eqIdx);
    const value = part.slice(eqIdx + 1);
    if (key.length === 0) throw new QRPayloadError('invalidURI');
    params.set(key, value);
  }
  return params;
}

/** IdentityCodec.swift:196-271 decodeURI — the whole inbound parser. */
export function decodeURI(uri) {
  const sep = uri.indexOf('://'); // L197 `range(of: "://")` — first occurrence
  if (sep < 0) throw new QRPayloadError('invalidURI');
  const scheme = uri.slice(0, sep);
  if (scheme !== 'linkup') throw new QRPayloadError('unsupportedScheme', scheme); // L201

  const remainder = uri.slice(sep + 3);
  const q = remainder.indexOf('?'); // L206 `firstIndex(of: "?")`
  if (q < 0) throw new QRPayloadError('invalidURI');
  const host = remainder.slice(0, q);
  const rawQuery = remainder.slice(q + 1);

  const params = parseQueryParameters(rawQuery); // L212

  if (!params.has('v')) throw new QRPayloadError('missingParameter', 'v'); // L214
  if (params.get('v') !== '1') throw new QRPayloadError('unsupportedVersion', params.get('v')); // L217

  switch (host) {
    case 'pair': {
      if (!params.has('id')) throw new QRPayloadError('missingParameter', 'id'); // L222
      const idHex = params.get('id');
      // L224-228: exactly 16 chars, already lowercase, decodable, not reserved.
      if (!(swiftCharCount(idHex) === 16 && idHex === idHex.toLowerCase())) {
        throw new QRPayloadError('invalidParameter', 'id');
      }
      const userId = dataFromHexString(idHex);
      if (userId === null || !isValidUserId(userId)) {
        throw new QRPayloadError('invalidParameter', 'id');
      }
      if (!params.has('n')) throw new QRPayloadError('missingParameter', 'n'); // L232
      const rawName = params.get('n');
      const name = rfc3986PercentDecode(rawName); // L234
      // L235-238: non-nil, NOT empty, <= 32 UTF-8 bytes.  NOTE: no blank/whitespace
      // check and no trimming here — that asymmetry vs android/…/QrPayloadCodec.kt:95.
      if (name === null || name.length === 0 || utf8Encoder.encode(name).length > MAX_DISPLAY_NAME_BYTES) {
        throw new QRPayloadError('invalidParameter', 'n');
      }
      return { kind: 'pair', userId, displayName: name };
    }
    case 'org': {
      if (!params.has('kid')) throw new QRPayloadError('missingParameter', 'kid');
      const kidStr = params.get('kid');
      // L241-243: non-empty, every byte is an ASCII digit, and fits in UInt8.
      const allDigits = kidStr.length > 0 && [...kidStr].every((c) => c >= '0' && c <= '9');
      if (!(allDigits && Number(kidStr) <= 255)) {
        throw new QRPayloadError('invalidParameter', 'kid');
      }
      if (!params.has('pk')) throw new QRPayloadError('missingParameter', 'pk');
      const pkHex = params.get('pk');
      if (!(swiftCharCount(pkHex) === 64 && pkHex === pkHex.toLowerCase())) {
        throw new QRPayloadError('invalidParameter', 'pk');
      }
      const publicKey = dataFromHexString(pkHex);
      if (publicKey === null || publicKey.length !== 32) {
        throw new QRPayloadError('invalidParameter', 'pk');
      }
      if (!params.has('l')) throw new QRPayloadError('missingParameter', 'l');
      const label = rfc3986PercentDecode(params.get('l'));
      if (label === null || label.length === 0) {
        throw new QRPayloadError('invalidParameter', 'l');
      }
      return { kind: 'org', keyId: Number(kidStr), publicKey, label };
    }
    default:
      throw new QRPayloadError('unsupportedHost', host); // L266
  }
}

/** IdentityCodec.swift:182-194 encodeURI. */
export function encodeURI(payload) {
  if (payload.kind === 'pair') {
    const truncated = truncateDisplayName(payload.displayName);
    return `linkup://pair?v=1&id=${hexString(payload.userId)}&n=${rfc3986PercentEncode(truncated)}`;
  }
  if (payload.kind === 'org') {
    return `linkup://org?v=1&kid=${payload.keyId}&pk=${hexString(payload.publicKey)}&l=${rfc3986PercentEncode(payload.label)}`;
  }
  throw new Error('unknown payload');
}

/** AppState.swift:428-452 handleURIString minus the UserDefaults side effects:
 *  L432 trims whitespace+newlines around the *whole* URI, then decodes. */
export function handleURIString(raw) {
  const trimmed = raw.replace(/^[\s\u00a0]+|[\s\u00a0]+$/g, '');
  try {
    return { ok: true, payload: decodeURI(trimmed), error: null };
  } catch (error) {
    return { ok: false, payload: null, error };
  }
}

/** AppState.swift:454-472 describeQRError — the exact string the sheet shows. */
export function describeQRError(error) {
  if (error instanceof QRPayloadError) {
    switch (error.kind) {
      case 'invalidURI':
        return 'Invalid LinkUp URI format.';
      case 'unsupportedScheme':
        return `Unsupported URI scheme '${error.detail}'. Expected linkup://.`;
      case 'unsupportedHost':
        return `Unknown linkup:// action '${error.detail}'.`;
      case 'unsupportedVersion':
        return `Unsupported QR version v=${error.detail}. Only v=1 is supported.`;
      case 'missingParameter':
        return `Missing required QR parameter '${error.detail}'.`;
      case 'invalidParameter':
        return `Invalid value for QR parameter '${error.detail}'.`;
    }
  }
  return String(error);
}

/** AppState.swift:474-482 addOrUpdateFriend — no self-pair guard, no friend cap. */
export function addOrUpdateFriend(friends, { userId, displayName }) {
  const idHex = hexString(userId);
  const idx = friends.findIndex((f) => f.idHex === idHex);
  if (idx >= 0) friends[idx].displayName = displayName; // L476 update in place
  else friends.push({ idHex, displayName }); // L478
  return friends;
}
