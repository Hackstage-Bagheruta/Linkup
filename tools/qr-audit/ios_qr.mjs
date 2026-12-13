// Executable transcription of the iOS §8 QR codec **as of main@5f5b49a** (v1.3, `v=2` pairing).
//
// Source of truth (read-only):
//   ios/LinkUp/Protocol/IdentityCodec.swift — base64url (L47-80), QRPayload encodeURI (L236-255),
//                                             decodeURI (L258-380)
//   ios/LinkUp/AppState.swift               — handleScannedQRURI (L3118-…), own-QR refusal (L3130-3143),
//                                             handleURIString, ownPairingV2URI (L2954)
//   ios/LinkUp/Views/QRScannerView.swift    — AVCaptureSession-based scanner (L436), parse call (L356)
//
// History: revision R1 of this audit (tools/… @ b6531f2) transcribed a v=1-only codec with no
// scanner. fix/qr-pairing (e990254) replaced both. The R1 conclusions are kept in
// docs/ops/QR-PAIRING-AUDIT-IOS.md §8; this file tracks main.
//
// THIS IS NOT THE SWIFT BINARY (no swiftc/xcodebuild on this host). The test suite proves the
// transcription reproduces the expectations committed in ios/LinkUpTests/*.swift and the shared
// fixtures, so a divergence it reports is a real code divergence.

const MAX_DISPLAY_NAME_BYTES = 32; // BLEConstants.swift:26
const QR_TOKEN_BYTES = 16;

const utf8Encoder = new TextEncoder();
const utf8Decoder = new TextDecoder('utf-8', { fatal: true });

function swiftCharCount(s) {
  return [...s].length;
}

// IdentityCodec.swift:37-44 hexNibble
function hexNibble(ascii) {
  if (ascii >= 48 && ascii <= 57) return ascii - 48;
  if (ascii >= 65 && ascii <= 70) return ascii - 65 + 10;
  if (ascii >= 97 && ascii <= 102) return ascii - 97 + 10;
  return null;
}

export function dataFromHexString(s) {
  const bytes = utf8Encoder.encode(s);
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

export function hexString(bytes) {
  return [...bytes].map((b) => b.toString(16).padStart(2, '0')).join('');
}

// IdentityCodec.swift:73-77
export function isValidUserId(bytes) {
  if (bytes.length !== 8) return false;
  if (bytes.every((b) => b === 0x00)) return false;
  if (bytes.every((b) => b === 0xff)) return false;
  return true;
}

// IdentityCodec.swift:92-110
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

// ---- base64url (IdentityCodec.swift:47-80) -------------------------------

/** IdentityCodec.swift:47-52 — unpadded RFC 4648 §5. */
export function base64URLEncodedString(bytes) {
  return Buffer.from(bytes).toString('base64url');
}

/** IdentityCodec.swift:56-80 — strict AND canonical: charset check (no `=`, `+`, `/`),
 *  `count % 4 != 1`, decode, then `decoded.base64URLEncodedString() == string`. */
export function dataFromBase64URLUnpadded(string) {
  if (!string || string.length === 0 || string.length % 4 === 1) return null;
  if (!/^[A-Za-z0-9_-]+$/.test(string)) return null;
  let decoded;
  try {
    decoded = Buffer.from(string, 'base64url');
  } catch {
    return null;
  }
  if (Buffer.from(decoded).toString('base64url') !== string) return null; // non-canonical trailing bits
  return Uint8Array.from(decoded);
}

// ---- RFC 3986 (IdentityCodec.swift:333-... ) -----------------------------

function isUnreserved(byte) {
  return (
    (byte >= 0x41 && byte <= 0x5a) ||
    (byte >= 0x61 && byte <= 0x7a) ||
    (byte >= 0x30 && byte <= 0x39) ||
    byte === 0x2d ||
    byte === 0x2e ||
    byte === 0x5f ||
    byte === 0x7e
  );
}

export function rfc3986PercentEncode(s) {
  const hex = '0123456789ABCDEF';
  let out = '';
  for (const byte of utf8Encoder.encode(s)) {
    if (isUnreserved(byte)) out += String.fromCharCode(byte);
    else out += '%' + hex[byte >> 4] + hex[byte & 0x0f];
  }
  return out;
}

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
  try {
    return utf8Decoder.decode(Uint8Array.from(decoded));
  } catch {
    return null;
  }
}

// ---- QRPayload ------------------------------------------------------------

export class QRPayloadError extends Error {
  constructor(kind, detail) {
    super(`${kind}${detail === undefined ? '' : `(${detail})`}`);
    this.kind = kind;
    this.detail = detail;
  }
}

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

/** IdentityCodec.swift:236-255 encodeURI — v1 pair, v2 pair, v1 org. */
export function encodeURI(payload) {
  switch (payload.kind) {
    case 'pair': {
      const truncated = truncateDisplayName(payload.displayName);
      return `linkup://pair?v=1&id=${hexString(payload.userId)}&n=${rfc3986PercentEncode(truncated)}`;
    }
    case 'pairV2': {
      const truncated = truncateDisplayName(payload.displayName);
      return (
        `linkup://pair?v=2&id=${hexString(payload.userId)}&n=${rfc3986PercentEncode(truncated)}` +
        `&pk=${base64URLEncodedString(payload.x25519PublicKey)}` +
        `&ik=${base64URLEncodedString(payload.ed25519PublicKey)}` +
        `&t=${base64URLEncodedString(payload.token)}`
      );
    }
    case 'org':
      return `linkup://org?v=1&kid=${payload.keyId}&pk=${hexString(payload.publicKey)}&l=${rfc3986PercentEncode(payload.label)}`;
    default:
      throw new Error('unknown payload');
  }
}

/** IdentityCodec.swift:258-380 decodeURI — accepts pair v1|v2 and org v1. */
export function decodeURI(uri) {
  const sep = uri.indexOf('://');
  if (sep < 0) throw new QRPayloadError('invalidURI');
  const scheme = uri.slice(0, sep);
  if (scheme !== 'linkup') throw new QRPayloadError('unsupportedScheme', scheme);

  const remainder = uri.slice(sep + 3);
  const q = remainder.indexOf('?');
  if (q < 0) throw new QRPayloadError('invalidURI');
  const host = remainder.slice(0, q);
  const rawQuery = remainder.slice(q + 1);

  const params = parseQueryParameters(rawQuery);
  if (!params.has('v')) throw new QRPayloadError('missingParameter', 'v');
  const version = params.get('v');

  switch (host) {
    case 'pair': {
      if (!(version === '1' || version === '2')) {
        throw new QRPayloadError('unsupportedVersion', version); // L282-284
      }
      if (!params.has('id')) throw new QRPayloadError('missingParameter', 'id');
      const idHex = params.get('id');
      if (!(swiftCharCount(idHex) === 16 && idHex === idHex.toLowerCase())) {
        throw new QRPayloadError('invalidParameter', 'id');
      }
      const userId = dataFromHexString(idHex);
      if (userId === null || !isValidUserId(userId)) {
        throw new QRPayloadError('invalidParameter', 'id');
      }
      if (!params.has('n')) throw new QRPayloadError('missingParameter', 'n');
      const rawName = params.get('n');
      // L296-302: raw '+' and raw U+0020 are refused outright, and only U+0020 —
      // unlike Android (QrPayloadCodec.kt:133-135) which refuses *any* raw whitespace.
      const name = rfc3986PercentDecode(rawName);
      if (
        rawName.includes('+') ||
        rawName.includes(' ')
        || name === null
        || name.length === 0
        || utf8Encoder.encode(name).length > MAX_DISPLAY_NAME_BYTES
      ) {
        throw new QRPayloadError('invalidParameter', 'n');
      }
      if (version === '1') return { kind: 'pair', userId, displayName: name };

      // v=2: pk 43 b64url -> 32 B, ik 43 -> 32 B, t 22 -> 16 B (L307-334)
      const fields = [
        ['pk', 43, 32],
        ['ik', 43, 32],
        ['t', 22, QR_TOKEN_BYTES],
      ];
      const decoded = {};
      for (const [key, chars, bytes] of fields) {
        if (!params.has(key)) throw new QRPayloadError('missingParameter', key);
        const raw = params.get(key);
        if (swiftCharCount(raw) !== chars) throw new QRPayloadError('invalidParameter', key);
        const value = dataFromBase64URLUnpadded(raw);
        if (value === null || value.length !== bytes) {
          throw new QRPayloadError('invalidParameter', key);
        }
        decoded[key] = value;
      }
      return {
        kind: 'pairV2',
        userId,
        displayName: name,
        x25519PublicKey: decoded.pk,
        ed25519PublicKey: decoded.ik,
        token: decoded.t,
      };
    }
    case 'org': {
      if (version !== '1') throw new QRPayloadError('unsupportedVersion', version); // L341-343
      if (!params.has('kid')) throw new QRPayloadError('missingParameter', 'kid');
      const kidStr = params.get('kid');
      const allDigits = kidStr.length > 0 && [...kidStr].every((c) => c >= '0' && c <= '9');
      if (!(allDigits && Number(kidStr) <= 255)) throw new QRPayloadError('invalidParameter', 'kid');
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
      const rawLabel = params.get('l');
      // L360-364: the org branch *does* carry the raw '+' / U+0020 guard, exactly like `n`.
      // R2 @5fcbfce dropped it from this transcription, so B-08/B-09 were reported as
      // divergences that do not exist on main. The real label divergence is the whitespace
      // *class* (raw TAB / newline, B-18/B-19) plus the blank `%20` label (B-10).
      if (rawLabel.includes('+') || rawLabel.includes(' ')) {
        throw new QRPayloadError('invalidParameter', 'l');
      }
      const label = rfc3986PercentDecode(rawLabel);
      if (label === null || label.length === 0) throw new QRPayloadError('invalidParameter', 'l');
      return { kind: 'org', keyId: Number(kidStr), publicKey, label };
    }
    default:
      throw new QRPayloadError('unsupportedHost', host);
  }
}

/** AppState.swift:3118-… handleScannedQRURI: the real inbound path used by the scanner and the
 *  paste field. Own-QR is refused first; a keyless v1 QR is refused with "ask your friend to
 *  update LinkUp" (AUDIT-3); a v2 QR starts the LOW-2 handshake. `pairingOutcome` models only
 *  the local decision (PairingEngine.scanDecision), not the BLE transcript. */
export function handleScannedQRURI(raw, ownUserIdHex, pairingState = {}) {
  const trimmed = raw.replace(/^[\s\u00a0]+|[\s\u00a0]+$/g, '');
  let payload;
  try {
    payload = decodeURI(trimmed);
  } catch (error) {
    return { ok: false, message: describeQRError(error), error };
  }

  if (payload.kind === 'pair') {
    // L3126-3136: never add a keyless friend.
    const message =
      hexString(payload.userId) === ownUserIdHex
        ? "That's your own LinkUp QR code."
        : 'Ask your friend to update LinkUp.';
    return { ok: false, message, error: null };
  }

  if (payload.kind === 'pairV2') {
    if (hexString(payload.userId) === ownUserIdHex) {
      return { ok: false, message: "That's your own LinkUp QR code.", error: null }; // L3139-3143
    }
    const session = pairingState[hexString(payload.userId)];
    if (session === 'responding') return { ok: true, outcome: 'alreadyResponding', payload };
    if (session === 'waiting') return { ok: true, outcome: 'alreadyWaiting', payload };
    return { ok: true, outcome: 'start', payload };
  }

  // org: local key import, no pairing
  return { ok: true, outcome: 'organizerKey', payload };
}

/** AppState.swift:454-472 describeQRError */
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

/** AppState.swift:3255-3288 addOrUpdateFriend — now stores the LOW-2 key material, still no
 *  self-pair guard here (the guard moved up into handleScannedQRURI). */
export function addOrUpdateFriend(friends, { userId, displayName, ed25519PublicKey, x25519PublicKey }) {
  const idHex = hexString(userId);
  const idx = friends.findIndex((f) => f.idHex === idHex);
  if (idx >= 0) {
    friends[idx].displayName = displayName;
    if (ed25519PublicKey) friends[idx].ed25519PublicKey = ed25519PublicKey;
    if (x25519PublicKey) friends[idx].x25519PublicKey = x25519PublicKey;
    return friends[idx];
  }
  const created = { idHex, displayName, ed25519PublicKey, x25519PublicKey };
  friends.push(created);
  return created;
}
