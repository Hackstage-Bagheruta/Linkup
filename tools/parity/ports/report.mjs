/**
 * BUGHUNT-3: LOW-6 REPORT / VOTE / RESOLVE — three implementations, one verdict vocabulary.
 *
 * reference: core/reports/report.mjs `decodeFrame` (imported, not transcribed — it IS the reference).
 * ios:       ios/LinkUp/Protocol/IssueReportCodec.swift `decode(frame:keyStore:)` (:67-133) with the
 *            §6.1 reason mapping of `dropReason(for:)` (:139-160).
 * android:   FrameCodec.kt BCAST report/vote/resolve branch (:334-379) then OrgKeyStore.kt
 *            `verifyBroadcast` (:106-141).
 *
 * Every implementation reduces to {decision: 'accept'|'drop', reason: <canonical DropReason>}; the driver
 * compares decisions across all three and reasons between the two ports (core has its own vector vocabulary).
 */

import { decodeFrame as coreDecodeFrame } from '../../../core/reports/report.mjs';
import { androidDecode, androidInBounds, iosDecode, referenceInBounds } from './frames.mjs';
import crypto from 'node:crypto';

const fromHex = (s) => Buffer.from(s, 'hex');
const u16 = (b, o) => (b[o] << 8) | b[o + 1];
const u32 = (b, o) => ((b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3]) >>> 0;
const i32 = (b, o) => u32(b, o) | 0;
const eq = (a, b) => a.length === b.length && Buffer.compare(a, b) === 0;

const CATEGORY_TTL = [1800, 1800, 1200, 3600, 1800, 3600, 10800, 10800, 7200, 1800];
const MAX_VOTE_TTL = 3600;
const SELF_SIGNED_KEY_ID = 0;
const K_REPORT = 3;
const K_VOTE = 4;
const K_RESOLVE = 5;

function ed25519Verify(pk32, msg, sig64) {
  try {
    const spki = Buffer.concat([fromHex('302a300506032b6570032100'), pk32]);
    const key = crypto.createPublicKey({ key: spki, format: 'der', type: 'spki' });
    return crypto.verify(null, msg, key, sig64);
  } catch {
    return false;
  }
}
const srcIdFor = (pk32) => crypto.createHash('sha256').update(pk32).digest().subarray(0, 8);
const u16be = (n) => {
  const b = Buffer.alloc(2);
  b.writeUInt16BE(n & 0xffff);
  return b;
};
const u32be = (n) => {
  const b = Buffer.alloc(4);
  b.writeUInt32BE(n >>> 0);
  return b;
};
const signedOf = (f) =>
  Buffer.concat([
    Buffer.from([1, f.type, f.rawFlags, 0, f.maxHops, 0]),
    f.msgId,
    u32be(f.createdAt),
    u16be(f.ttlSec),
    f.srcId,
    f.dstId,
    u16be(f.payload.length),
    f.payload,
  ]);

// MARK: - reference (core)

export function referenceReportVerify(frameHex, { orgKeys = {} } = {}) {
  const r = coreDecodeFrame(frameHex, orgKeys);
  return r.ok
    ? { decision: 'accept', reason: null, where: 'core/reports/report.mjs:205' }
    : { decision: 'drop', reason: r.reason, where: 'core/reports/report.mjs:205' };
}

// MARK: - iOS: IssueReportCodec.decode(frame:keyStore:) + dropReason(for:)

const IOS_REASON = {
  signature: 'bad_signature',
  unknown_key: 'unknown_key',
  src_id: 'organizer_source',
  src_id_reserved: 'source',
  dst_id: 'destination',
  length: 'length_mismatch',
  not_bcast: 'type',
  unknown_kind: 'broadcast_kind',
  key_id: 'broadcast_kind',
  payload_len: 'payload_len',
  payload_version: 'payload_len',
  category: 'payload_len',
  out_of_bounds: 'payload_len',
  vote_value: 'payload_len',
  ttl: 'ttl',
};
const iosDrop = (e) => ({ decision: 'drop', reason: IOS_REASON[e], issueReason: e, where: 'IssueReportCodec.swift:139' });

/**
 * `frame` is a frame that already passed SPEC §5 (FrameCodec.swift), exactly how the port calls it.
 * iOS order (IssueReportCodec.swift:76-132): kind → key_id → version → signature present → resolve chain /
 * report-vote chain. NOTE :83-89 put the key_id check BEFORE the payload-version check; core (report.mjs:238)
 * checks kind → version → key_id. Both accept/reject the same frames; the reason can differ on a frame that
 * is bad in both fields.
 */
export function iosReportVerify(frameHex, { orgKeys = {} } = {}) {
  const dec = iosDecode(fromHex(frameHex));
  if (!dec.ok) return { decision: 'drop', reason: dec.reason, where: 'FrameCodec.swift:503' };
  return iosReportVerifyFrame(dec.frame, orgKeys);
}

export function iosReportVerifyFrame(f, orgKeys = {}) {
  // :77-79
  if (f.type !== 3) return iosDrop('not_bcast');
  if (!eq(f.dstId, Buffer.alloc(8, 0xff))) return iosDrop('dst_id');
  if (eq(f.srcId, Buffer.alloc(8, 0)) || eq(f.srcId, Buffer.alloc(8, 0xff))) return iosDrop('src_id_reserved');
  const payload = f.payload;
  if (payload.length < 3) return iosDrop('payload_len');
  const keyId = payload[0];
  const kind = payload[1];
  if (![K_REPORT, K_VOTE, K_RESOLVE].includes(kind)) return iosDrop('unknown_kind');
  // :89 key_id BEFORE version (Android order); core checks version first.
  if (kind !== K_RESOLVE && keyId !== SELF_SIGNED_KEY_ID) return iosDrop('key_id');
  if (payload[2] !== 1) return iosDrop('payload_version');
  if (!f.signature || f.signature.length !== 64) return iosDrop('signature');

  if (kind === K_RESOLVE) {
    if (payload.length !== 11) return iosDrop('payload_len');
    const pkHex = orgKeys[keyId];
    if (keyId === SELF_SIGNED_KEY_ID || !pkHex) return iosDrop('unknown_key');
    const pk = fromHex(pkHex);
    if (!srcIdFor(pk).equals(f.srcId)) return iosDrop('src_id');
    if (!ed25519Verify(pk, signedOf(f), f.signature)) return iosDrop('signature');
    return { decision: 'accept', reason: null, where: 'IssueReportCodec.swift:96' };
  }

  // REPORT / VOTE: self-signed by the key inside the payload.
  // REPORT and VOTE payloads are both exactly 44 bytes (:117-118).
  if (payload.length !== 44) return iosDrop('payload_len');
  const pk = payload.subarray(12, 44);
  if (!srcIdFor(pk).equals(f.srcId)) return iosDrop('src_id');
  if (!ed25519Verify(pk, signedOf(f), f.signature)) return iosDrop('signature');

  if (kind === K_REPORT) {
    const cat = payload[3];
    if (cat > 9) return iosDrop('category');
    const latE6 = i32(payload, 4);
    const lonE6 = i32(payload, 8);
    // iOS IssueReports.swift:78-80 -> single festival bbox (MeetLink.festivalBounds)
    if (!referenceInBounds(latE6, lonE6)) return iosDrop('out_of_bounds');
    if (f.ttlSec !== CATEGORY_TTL[cat]) return iosDrop('ttl');
    return { decision: 'accept', reason: null, where: 'IssueReportCodec.swift:120' };
  }
  if (payload[3] > 1) return iosDrop('vote_value');
  if (f.ttlSec > MAX_VOTE_TTL) return iosDrop('ttl');
  return { decision: 'accept', reason: null, where: 'IssueReportCodec.swift:131' };
}

// MARK: - Android: FrameCodec.decode BCAST branch + OrgKeyStore.verifyBroadcast

export function androidReportVerify(frameHex, { orgKeys = {} } = {}) {
  const dec = androidDecode(fromHex(frameHex));
  if (!dec.ok) return { decision: 'drop', reason: dec.reason, where: 'FrameCodec.kt:' + dec.where.split(':')[1] };
  const f = dec.frame;
  if (f.type !== 3) return { decision: 'drop', reason: 'type', where: 'OrgKeyStore.kt:108' };
  const keyId = f.payload[0];
  const kind = f.payload[1];
  const sig = f.signature;
  if (!sig) return { decision: 'drop', reason: 'bad_signature', where: 'OrgKeyStore.kt:112' };

  // OrgKeyStore.kt:113-127 (REPORT / VOTE: self-signed). The payload-shape checks already ran in FrameCodec.
  if (kind === K_REPORT || kind === K_VOTE) {
    if (keyId !== SELF_SIGNED_KEY_ID || f.payload.length < 44)
      return { decision: 'drop', reason: 'unknown_key', where: 'OrgKeyStore.kt:114' };
    const pk = f.payload.subarray(12, 44);
    if (!srcIdFor(pk).equals(f.srcId))
      return { decision: 'drop', reason: 'organizer_source', where: 'OrgKeyStore.kt:118' };
    return ed25519Verify(pk, signedOf(f), sig)
      ? { decision: 'accept', reason: null, where: 'OrgKeyStore.kt:122' }
      : { decision: 'drop', reason: 'bad_signature', where: 'OrgKeyStore.kt:125' };
  }
  // :128-141 organizer-signed (RESOLVE and the alert/stage/heatmap kinds).
  if (keyId === SELF_SIGNED_KEY_ID) return { decision: 'drop', reason: 'unknown_key', where: 'OrgKeyStore.kt:129' };
  const pkHex = orgKeys[keyId];
  if (!pkHex) return { decision: 'drop', reason: 'unknown_key', where: 'OrgKeyStore.kt:131' };
  const pk = fromHex(pkHex);
  if (!srcIdFor(pk).equals(f.srcId))
    return { decision: 'drop', reason: 'organizer_source', where: 'OrgKeyStore.kt:133' };
  return ed25519Verify(pk, signedOf(f), sig)
    ? { decision: 'accept', reason: null, where: 'OrgKeyStore.kt:136' }
    : { decision: 'drop', reason: 'bad_signature', where: 'OrgKeyStore.kt:139' };
}

export { androidInBounds, referenceInBounds };

// MARK: - Android's SECOND report decoder: ReportProtocol.decodeFrame (:343-460)
//
// The shipped BLE path is ReportProtocol.decodeFrame? No — the wire pipeline is FrameCodec.decode +
// OrgKeyStore.verifyBroadcast (androidWireVerify above). `decodeFrame` is the vector/server-sync path, and it
// reproduces core's order and reason vocabulary. The two Android entry points disagree on tampered frames
// (see the `report/vector-path` suite), so both are transcribed and reported separately.

export function androidVectorDecode(frameHex, { orgKeys = {} } = {}) {
  const raw = fromHex(frameHex);
  if (raw.length < 38) return { decision: 'drop', reason: 'length', where: 'ReportProtocol.kt:344' };
  if (raw[0] !== 1 || raw[1] !== 3) return { decision: 'drop', reason: 'not_bcast', where: 'ReportProtocol.kt:345' };
  const hopCount = raw[3];
  const payloadLen = u16(raw, 36);
  const traceEnd = 38 + 8 * hopCount;
  if (raw.length !== traceEnd + payloadLen + 64)
    return { decision: 'drop', reason: 'length', where: 'ReportProtocol.kt:352' };
  const dstId = raw.subarray(28, 36);
  if (!eq(dstId, Buffer.alloc(8, 0xff))) return { decision: 'drop', reason: 'dst_id', where: 'ReportProtocol.kt:356' };
  const srcId = raw.subarray(20, 28);
  if (eq(srcId, Buffer.alloc(8, 0)) || eq(srcId, Buffer.alloc(8, 0xff)))
    return { decision: 'drop', reason: 'src_id_reserved', where: 'ReportProtocol.kt:358' };
  const payload = raw.subarray(traceEnd, traceEnd + payloadLen);
  const sig = raw.subarray(traceEnd + payloadLen);
  if (payload.length < 3) return { decision: 'drop', reason: 'payload_len', where: 'ReportProtocol.kt:363' };
  const keyId = payload[0];
  const kind = payload[1];
  if (![3, 4, 5].includes(kind)) return { decision: 'drop', reason: 'unknown_kind', where: 'ReportProtocol.kt:372' };
  if (payload[2] !== 1) return { decision: 'drop', reason: 'payload_version', where: 'ReportProtocol.kt:378' };

  const signed = Buffer.concat([raw.subarray(0, 38), payload]);
  signed[3] = 0;

  if (kind === 5) {
    if (payloadLen !== 11) return { decision: 'drop', reason: 'payload_len', where: 'ReportProtocol.kt:388' };
    const pkHex = orgKeys[keyId];
    if (keyId === 0 || !pkHex) return { decision: 'drop', reason: 'unknown_key', where: 'ReportProtocol.kt:392' };
    const pk = fromHex(pkHex);
    if (!srcIdFor(pk).equals(srcId)) return { decision: 'drop', reason: 'src_id', where: 'ReportProtocol.kt:395' };
    if (!ed25519Verify(pk, signed, sig)) return { decision: 'drop', reason: 'signature', where: 'ReportProtocol.kt:396' };
    return { decision: 'accept', reason: null, where: 'ReportProtocol.kt:398' };
  }
  if (keyId !== 0) return { decision: 'drop', reason: 'key_id', where: 'ReportProtocol.kt:412' };
  if (payloadLen !== 44) return { decision: 'drop', reason: 'payload_len', where: 'ReportProtocol.kt:418' };
  const pk = payload.subarray(12, 44);
  if (!srcIdFor(pk).equals(srcId)) return { decision: 'drop', reason: 'src_id', where: 'ReportProtocol.kt:421' };
  if (!ed25519Verify(pk, signed, sig)) return { decision: 'drop', reason: 'signature', where: 'ReportProtocol.kt:422' };
  if (kind === 3) {
    const cat = payload[3];
    if (cat > 9) return { decision: 'drop', reason: 'category', where: 'ReportProtocol.kt:426' };
    const latE6 = i32(payload, 4);
    const lonE6 = i32(payload, 8);
    // :195 inBounds -> VENUE_BOUNDS (nibiru + halo), while core/iOS use nibiru only.
    if (!androidInBounds(latE6, lonE6)) return { decision: 'drop', reason: 'out_of_bounds', where: 'ReportProtocol.kt:430' };
    const ttlSec = u16(raw, 18);
    if (ttlSec !== CATEGORY_TTL[cat]) return { decision: 'drop', reason: 'ttl', where: 'ReportProtocol.kt:431' };
    return { decision: 'accept', reason: null, where: 'ReportProtocol.kt:432' };
  }
  if (payload[3] > 1) return { decision: 'drop', reason: 'vote_value', where: 'ReportProtocol.kt:447' };
  if (u16(raw, 18) > MAX_VOTE_TTL) return { decision: 'drop', reason: 'ttl', where: 'ReportProtocol.kt:449' };
  return { decision: 'accept', reason: null, where: 'ReportProtocol.kt:450' };
}
