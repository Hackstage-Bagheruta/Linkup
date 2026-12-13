/**
 * BUGHUNT-3 (fb8749a3): byte-level transcriptions of the two client frame decoders + the §6.1 receive
 * pipeline, so the same bytes can be pushed through all three implementations and the verdicts diffed.
 *
 * NOT production code and NOT a re-implementation to be "fixed": every branch cites the Swift/Kotlin line it
 * transcribes. When a port changes, this file must be updated in the same change or the parity suite lies.
 *
 * Reference: core is `fixtures/test_vectors.py` for the wire (the generator of fixtures/ble-v1.json) and
 * `core/*.mjs` for every payload codec. Both ports are transcribed as they ARE, not as they should be.
 */

// MARK: - Shared constants (SPEC §5; values read from both ports' constants files)

export const SPEC = Object.freeze({
  version: 0x01,
  headerSize: 38,
  idSize: 8,
  sigSize: 64,
  maxFrameSize: 512,
  maxHops: 2,
  minTtl: 1,
  maxTtl: 21600,
  locTtlMax: 60,
  friendReqTtlMax: 600,
  friendAckTtlMax: 60,
  friendConfirmTtlMax: 60,
  msgPayloadMin: 1,
  msgPayloadMax: 280,
  receiptPayloadLen: 8,
  bcastPayloadMin: 3,
  bcastPayloadMax: 394,
  alertBodyMin: 1,
  alertBodyMax: 200,
  stageBodyMin: 1,
  stageBodyMax: 392,
  locPayloadLen: 44,
  friendReqPayloadMin: 82,
  friendReqPayloadMax: 113,
  friendAckPayloadLen: 40,
  friendConfirmPayloadLen: 24,
  clockSkewSec: 300,
  // iOS BLEConstants.swift:66 / Android BleSpec.kt:98 heatmap grace is NOT equal (see heatSkew below).
  BROADCAST_ID: Buffer.alloc(8, 0xff),
  ZERO_ID: Buffer.alloc(8, 0x00),
});

const TYPES = { MSG: 1, RECEIPT: 2, BCAST: 3, LOC: 4, FRIEND_REQ: 5, FRIEND_ACK: 6, FRIEND_CONFIRM: 7 };
const BC_KINDS = { ALERT: 1, STAGE: 2, REPORT: 3, VOTE: 4, RESOLVE: 5, HEATMAP: 6 };

/** iOS FrameType.isDirectOnly (FrameCodec.swift:27) == Android FrameType.isDirectOnly (FrameCodec.kt:18). */
const DIRECT_ONLY = new Set([TYPES.LOC, TYPES.FRIEND_REQ, TYPES.FRIEND_ACK, TYPES.FRIEND_CONFIRM]);
/** iOS FrameType.hasTrailingSignature (FrameCodec.swift:17) == Android (FrameCodec.kt:15). */
const HAS_SIGNATURE = new Set([TYPES.BCAST, TYPES.FRIEND_REQ, TYPES.FRIEND_ACK, TYPES.FRIEND_CONFIRM]);

const u16 = (b, o) => (b[o] << 8) | b[o + 1];
const u32 = (b, o) => ((b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3]) >>> 0;
const i32 = (b, o) => (u32(b, o) | 0);
const eq = (a, b) => a.length === b.length && Buffer.compare(a, b) === 0;

/**
 * UTF-8 validity the way each platform tests it.
 * iOS: `String(data:encoding:.utf8) != nil` (FrameCodec.swift:817) — Strict, rejects surrogates/overlongs.
 * Android: IdentityCodec.decodeStrictUtf8 (FrameCodec.kt:296) -> CharsetDecoder with REPORT.
 * Both are strict, so one shared strict check is faithful; the divergence hunt for these two is at
 * `String(decoding:)` variants, which neither port uses on the wire path.
 */
export function strictUtf8(buf) {
  try {
    new TextDecoder('utf-8', { fatal: true }).decode(buf);
    return true;
  } catch {
    return false;
  }
}

// MARK: - iOS: LinkUpFrame.decode (ios/LinkUp/Protocol/FrameCodec.swift:503) + validatePayload (:791)

/**
 * @returns {{ok:true, frame:object}|{ok:false, reason:string, where:string}}
 * reason strings are the canonical wire names both ports map to DropReason.wireName.
 */
export function iosDecode(raw) {
  const b = Buffer.from(raw);
  // :505-509
  if (b.length > SPEC.maxFrameSize) return { ok: false, reason: 'oversized', where: 'swift:505' };
  if (b.length < SPEC.headerSize) return { ok: false, reason: 'length_mismatch', where: 'swift:508' };
  // :515-518
  if (b[0] !== SPEC.version) return { ok: false, reason: 'version', where: 'swift:515' };
  // :521-523
  const type = b[1];
  if (!Object.values(TYPES).includes(type)) return { ok: false, reason: 'type', where: 'swift:521' };

  const rawFlags = b[2];
  const hopCount = b[3];
  const maxHops = b[4];
  // :530-545
  if (DIRECT_ONLY.has(type)) {
    // NOTE: iOS checks ONLY bit 0 on decode (`rawFlags & 0x01 == 0`), the SPEC §5.3 "flags = 0x00" is
    // enforced on send (validateForEncode :738 `rawFlags == 0`) — bits 1..7 are "ignored on receive" (§5.1).
    if ((rawFlags & 0x01) !== 0) return { ok: false, reason: 'payload_len', where: 'swift:531 (flags)' };
    if (maxHops !== 0) return { ok: false, reason: 'max_hops', where: 'swift:534' };
  } else if (maxHops > SPEC.maxHops) {
    return { ok: false, reason: 'max_hops', where: 'swift:539' };
  }
  if (hopCount > maxHops) return { ok: false, reason: 'hop_count', where: 'swift:545' };

  const msgId = b.subarray(6, 14); // :548
  const createdAt = u32(b, 14); // :551
  const ttlSec = u16(b, 18); // :554
  // :555-557 isValidTTL (:792)
  const ttlMax =
    type === TYPES.LOC || type === TYPES.FRIEND_ACK || type === TYPES.FRIEND_CONFIRM
      ? SPEC.friendAckTtlMax
      : type === TYPES.FRIEND_REQ
        ? SPEC.friendReqTtlMax
        : SPEC.maxTtl;
  if (ttlSec < SPEC.minTtl || ttlSec > ttlMax) return { ok: false, reason: 'ttl', where: 'swift:555/792' };

  const srcId = b.subarray(20, 28); // :560
  if (eq(srcId, SPEC.ZERO_ID) || eq(srcId, SPEC.BROADCAST_ID))
    return { ok: false, reason: 'source', where: 'swift:561' };
  const dstId = b.subarray(28, 36); // :565
  if (eq(dstId, SPEC.ZERO_ID)) return { ok: false, reason: 'destination', where: 'swift:566' };
  if (type === TYPES.BCAST ? !eq(dstId, SPEC.BROADCAST_ID) : eq(dstId, SPEC.BROADCAST_ID))
    return { ok: false, reason: 'destination', where: 'swift:568' };

  const payloadLen = u16(b, 36); // :578
  const hopTraceLen = SPEC.idSize * hopCount;
  const sigLen = HAS_SIGNATURE.has(type) ? SPEC.sigSize : 0;
  const expectedLen = SPEC.headerSize + hopTraceLen + payloadLen + sigLen;
  if (b.length !== expectedLen) return { ok: false, reason: 'length_mismatch', where: 'swift:583' };

  const cursor0 = SPEC.headerSize + hopTraceLen;
  const payload = b.subarray(cursor0, cursor0 + payloadLen);
  const signature = sigLen ? b.subarray(cursor0 + payloadLen, cursor0 + payloadLen + sigLen) : null;

  // validatePayload (:791)
  if (type === TYPES.MSG) {
    if (payloadLen < SPEC.msgPayloadMin || payloadLen > SPEC.msgPayloadMax)
      return { ok: false, reason: 'payload_len', where: 'swift:797' };
    if (!strictUtf8(payload)) return { ok: false, reason: 'invalid_utf8', where: 'swift:801' };
  } else if (type === TYPES.RECEIPT) {
    if (payloadLen !== SPEC.receiptPayloadLen) return { ok: false, reason: 'payload_len', where: 'swift:806' };
  } else if (type === TYPES.BCAST) {
    if (payloadLen < SPEC.bcastPayloadMin || payloadLen > SPEC.bcastPayloadMax)
      return { ok: false, reason: 'payload_len', where: 'swift:810' };
    const kind = payload[1];
    if (!Object.values(BC_KINDS).includes(kind))
      return { ok: false, reason: 'broadcast_kind', where: 'swift:814' };
    const body = payload.subarray(2);
    if (kind === BC_KINDS.ALERT) {
      if (body.length < SPEC.alertBodyMin || body.length > SPEC.alertBodyMax)
        return { ok: false, reason: 'payload_len', where: 'swift:818' };
      if (!strictUtf8(body)) return { ok: false, reason: 'invalid_utf8', where: 'swift:821' };
    } else if (kind === BC_KINDS.STAGE) {
      if (body.length < SPEC.stageBodyMin || body.length > SPEC.stageBodyMax)
        return { ok: false, reason: 'payload_len', where: 'swift:826' };
      if (!strictUtf8(body)) return { ok: false, reason: 'invalid_utf8', where: 'swift:829' };
    }
    // :835-845 REPORT / VOTE / RESOLVE and HEATMAP: `break` — payload NOT validated here, the verifier does
    // it in the relay pipeline (IssueReportCodec / HeatmapCodec, RelayEngine.swift:369-392).
  } else if (type === TYPES.LOC) {
    if (payloadLen !== SPEC.locPayloadLen) return { ok: false, reason: 'payload_len', where: 'swift:848' };
  } else if (type === TYPES.FRIEND_REQ) {
    // FriendReqPayload.decode (:190): 82..113, nameLen 1..32, len == 81 + nameLen, strict UTF-8.
    if (payloadLen < SPEC.friendReqPayloadMin || payloadLen > SPEC.friendReqPayloadMax)
      return { ok: false, reason: 'payload_len', where: 'swift:191' };
    const nameLen = payload[80];
    if (nameLen < 1 || nameLen > 32) return { ok: false, reason: 'payload_len', where: 'swift:199' };
    if (payloadLen !== 81 + nameLen) return { ok: false, reason: 'payload_len', where: 'swift:201' };
    if (!strictUtf8(payload.subarray(81, 81 + nameLen)))
      return { ok: false, reason: 'invalid_utf8', where: 'swift:205' };
  } else if (type === TYPES.FRIEND_ACK) {
    if (payloadLen !== SPEC.friendAckPayloadLen) return { ok: false, reason: 'payload_len', where: 'swift:857' };
  } else if (type === TYPES.FRIEND_CONFIRM) {
    if (payloadLen !== SPEC.friendConfirmPayloadLen)
      return { ok: false, reason: 'payload_len', where: 'swift:860' };
  }

  return {
    ok: true,
    frame: {
      type,
      rawFlags,
      hopCount,
      maxHops,
      msgId,
      createdAt,
      ttlSec,
      srcId,
      dstId,
      hopTrace: Array.from({ length: hopCount }, (_, i) =>
        b.subarray(SPEC.headerSize + 8 * i, SPEC.headerSize + 8 * i + 8),
      ),
      payload,
      signature,
      bcastKind: type === TYPES.BCAST && payload.length >= 2 ? payload[1] : null,
      bcastKeyId: type === TYPES.BCAST && payload.length >= 1 ? payload[0] : null,
      expiresAt: createdAt + ttlSec,
    },
  };
}

// MARK: - Android: FrameCodec.decode (android/.../protocol/FrameCodec.kt:208)

export function androidDecode(raw) {
  const b = Buffer.from(raw);
  // :209-214
  if (b.length > SPEC.maxFrameSize) return { ok: false, reason: 'oversized', where: 'kt:209' };
  if (b.length < SPEC.headerSize) return { ok: false, reason: 'length_mismatch', where: 'kt:212' };
  // :217-220
  if (b[0] !== SPEC.version) return { ok: false, reason: 'version', where: 'kt:218' };
  // :222-224
  const type = b[1];
  if (!Object.values(TYPES).includes(type)) return { ok: false, reason: 'type', where: 'kt:223' };

  const rawFlags = b[2];
  const hopCount = b[3];
  const maxHops = b[4];
  // :233-240 — Android never looks at flags on decode (not even bit 0).
  if (DIRECT_ONLY.has(type) && maxHops !== 0) return { ok: false, reason: 'max_hops', where: 'kt:233' };
  if (maxHops > SPEC.maxHops) return { ok: false, reason: 'max_hops', where: 'kt:236' };
  if (hopCount > maxHops) return { ok: false, reason: 'hop_count', where: 'kt:239' };

  const msgId = b.subarray(6, 14); // :241
  const createdAt = u32(b, 14); // :244
  const ttlSec = u16(b, 18); // :245
  // :246-256
  const ttlMax =
    type === TYPES.LOC
      ? SPEC.locTtlMax
      : type === TYPES.FRIEND_REQ
        ? SPEC.friendReqTtlMax
        : type === TYPES.FRIEND_ACK
          ? SPEC.friendAckTtlMax
          : type === TYPES.FRIEND_CONFIRM
            ? SPEC.friendConfirmTtlMax
            : SPEC.maxTtl;
  if (ttlSec < SPEC.minTtl || ttlSec > ttlMax) return { ok: false, reason: 'ttl', where: 'kt:253' };

  const srcId = b.subarray(20, 28); // :257
  if (eq(srcId, SPEC.ZERO_ID) || eq(srcId, SPEC.BROADCAST_ID))
    return { ok: false, reason: 'source', where: 'kt:259' };
  const dstId = b.subarray(28, 36); // :263
  if (eq(dstId, SPEC.ZERO_ID)) return { ok: false, reason: 'destination', where: 'kt:265' };
  if ((type === TYPES.BCAST) !== eq(dstId, SPEC.BROADCAST_ID))
    return { ok: false, reason: 'destination', where: 'kt:269' };

  const payloadLen = u16(b, 36); // :273
  const sigLen = HAS_SIGNATURE.has(type) ? SPEC.sigSize : 0;
  const expectedLen = SPEC.headerSize + SPEC.idSize * hopCount + payloadLen + sigLen;
  if (b.length !== expectedLen) return { ok: false, reason: 'length_mismatch', where: 'kt:277' };

  const cursor0 = SPEC.headerSize + SPEC.idSize * hopCount;
  const payload = b.subarray(cursor0, cursor0 + payloadLen);
  const signature = sigLen ? b.subarray(cursor0 + payloadLen, cursor0 + payloadLen + sigLen) : null;

  // :290-414 payload validation (NOTE: report/heatmap payloads are validated HERE, unlike iOS)
  if (type === TYPES.MSG) {
    if (payloadLen < SPEC.msgPayloadMin || payloadLen > SPEC.msgPayloadMax)
      return { ok: false, reason: 'payload_len', where: 'kt:292' };
    if (!strictUtf8(payload)) return { ok: false, reason: 'invalid_utf8', where: 'kt:295' };
  } else if (type === TYPES.RECEIPT) {
    if (payloadLen !== SPEC.receiptPayloadLen) return { ok: false, reason: 'payload_len', where: 'kt:300' };
  } else if (type === TYPES.BCAST) {
    if (payloadLen < SPEC.bcastPayloadMin || payloadLen > SPEC.bcastPayloadMax)
      return { ok: false, reason: 'payload_len', where: 'kt:305' };
    const keyId = payload[0];
    const kind = payload[1];
    if (!Object.values(BC_KINDS).includes(kind)) return { ok: false, reason: 'broadcast_kind', where: 'kt:309' };
    const bodyLen = payloadLen - 2;
    if (kind === BC_KINDS.ALERT) {
      if (keyId === 0) return { ok: false, reason: 'unknown_key', where: 'kt:314' };
      if (bodyLen < SPEC.alertBodyMin || bodyLen > SPEC.alertBodyMax)
        return { ok: false, reason: 'payload_len', where: 'kt:317' };
      if (!strictUtf8(payload.subarray(2))) return { ok: false, reason: 'invalid_utf8', where: 'kt:320' };
    } else if (kind === BC_KINDS.STAGE) {
      if (keyId === 0) return { ok: false, reason: 'unknown_key', where: 'kt:325' };
      if (bodyLen < SPEC.stageBodyMin || bodyLen > SPEC.stageBodyMax)
        return { ok: false, reason: 'payload_len', where: 'kt:328' };
      if (!strictUtf8(payload.subarray(2))) return { ok: false, reason: 'invalid_utf8', where: 'kt:331' };
    } else if (kind === BC_KINDS.REPORT) {
      // :334-353
      if (keyId !== 0) return { ok: false, reason: 'broadcast_kind', where: 'kt:335' };
      if (payloadLen !== 44 || payload[2] !== 1) return { ok: false, reason: 'payload_len', where: 'kt:338' };
      if (![0, 1, 2, 3, 4, 5, 6, 7, 8, 9].includes(payload[3]))
        return { ok: false, reason: 'payload_len', where: 'kt:343' };
      // ReportProtocol.inBounds -> VENUE_BOUNDS (ReportProtocol.kt:195) — DIVERGES from core/iOS.
      if (!androidInBounds(i32(payload, 4), i32(payload, 8)))
        return { ok: false, reason: 'payload_len', where: 'kt:351' };
      if (ttlSec !== ANDROID_CATEGORY_TTL[payload[3]])
        return { ok: false, reason: 'ttl', where: 'kt:354' };
    } else if (kind === BC_KINDS.VOTE) {
      // :357-369
      if (keyId !== 0) return { ok: false, reason: 'broadcast_kind', where: 'kt:358' };
      if (payloadLen !== 44 || payload[2] !== 1) return { ok: false, reason: 'payload_len', where: 'kt:361' };
      if (payload[3] > 1) return { ok: false, reason: 'payload_len', where: 'kt:366' };
      if (ttlSec < SPEC.minTtl || ttlSec > 3600) return { ok: false, reason: 'ttl', where: 'kt:369' };
    } else if (kind === BC_KINDS.RESOLVE) {
      // :371-379
      if (keyId === 0) return { ok: false, reason: 'unknown_key', where: 'kt:372' };
      if (payloadLen !== 11 || payload[2] !== 1) return { ok: false, reason: 'payload_len', where: 'kt:375' };
    } else if (kind === BC_KINDS.HEATMAP) {
      // :381-387
      if (!(keyId >= 1 && keyId <= 8)) return { ok: false, reason: 'broadcast_kind', where: 'kt:382' };
      if (ttlSec > 300) return { ok: false, reason: 'ttl', where: 'kt:383' };
      if (!androidHeatmapPayloadOk(payload, createdAt))
        return { ok: false, reason: 'payload_len', where: 'kt:384' };
    }
  } else if (type === TYPES.LOC) {
    if (payloadLen !== SPEC.locPayloadLen) return { ok: false, reason: 'payload_len', where: 'kt:412' };
  } else if (type === TYPES.FRIEND_REQ) {
    // :415-424
    if (payloadLen < SPEC.friendReqPayloadMin || payloadLen > SPEC.friendReqPayloadMax)
      return { ok: false, reason: 'payload_len', where: 'kt:416' };
    const nameLen = payload[80];
    if (nameLen < 1 || nameLen > 32 || payloadLen !== 81 + nameLen)
      return { ok: false, reason: 'payload_len', where: 'kt:420' };
    if (!strictUtf8(payload.subarray(81, 81 + nameLen)))
      return { ok: false, reason: 'invalid_utf8', where: 'kt:424' };
  } else if (type === TYPES.FRIEND_ACK) {
    if (payloadLen !== SPEC.friendAckPayloadLen) return { ok: false, reason: 'payload_len', where: 'kt:427' };
  } else if (type === TYPES.FRIEND_CONFIRM) {
    if (payloadLen !== SPEC.friendConfirmPayloadLen)
      return { ok: false, reason: 'payload_len', where: 'kt:431' };
  }

  return {
    ok: true,
    frame: {
      type,
      rawFlags,
      hopCount,
      maxHops,
      msgId,
      createdAt,
      ttlSec,
      srcId,
      dstId,
      hopTrace: Array.from({ length: hopCount }, (_, i) =>
        b.subarray(SPEC.headerSize + 8 * i, SPEC.headerSize + 8 * i + 8),
      ),
      payload,
      signature,
      bcastKind: type === TYPES.BCAST && payload.length >= 2 ? payload[1] : null,
      bcastKeyId: type === TYPES.BCAST && payload.length >= 1 ? payload[0] : null,
      expiresAt: createdAt + ttlSec,
    },
  };
}

// Android LOW-6 category TTLs (ReportProtocol.kt:22-31), identical to core CATEGORIES.
export const ANDROID_CATEGORY_TTL = Object.freeze([1800, 1800, 1200, 3600, 1800, 3600, 10800, 10800, 7200, 1800]);

/**
 * Android ReportProtocol.inBounds (ReportProtocol.kt:195) over ReportConstants.VENUE_BOUNDS
 * (ReportProtocol.kt:86-90): nibiru == core bbox, plus "halo" from fixtures/map/venues.json.
 * iOS IssueReports.swift:78-80 and core/reports/report.mjs:92 use the single nibiru bbox.
 */
const ANDROID_VENUE_BOUNDS = Object.freeze([
  { id: 'nibiru', minLat: 43_945_000, maxLat: 43_985_000, minLon: 28_610_000, maxLon: 28_665_000 },
  { id: 'halo', minLat: 44_470_520, maxLat: 44_479_880, minLon: 26_062_339, maxLon: 26_075_661 },
]);

export function androidInBounds(latE6, lonE6) {
  return ANDROID_VENUE_BOUNDS.some(
    (v) => latE6 >= v.minLat && latE6 <= v.maxLat && lonE6 >= v.minLon && lonE6 <= v.maxLon,
  );
}

/** iOS IssueReportRules.inBounds (IssueReports.swift:78) / core inBounds (report.mjs:92): nibiru only. */
export function referenceInBounds(latE6, lonE6) {
  const lat = latE6 / 1e6;
  const lon = lonE6 / 1e6;
  return lat >= 43.945 && lat <= 43.985 && lon >= 28.61 && lon <= 28.665;
}

/** Android heatmap payload check (HeatmapProtocol.decodePayload) — transcribed in ports/heat.mjs. */
let androidHeatmapPayloadOk = () => true;
export function _registerAndroidHeatmapPayloadCheck(fn) {
  androidHeatmapPayloadOk = fn;
}

// MARK: - §6.1 receive pipeline (expiry, clock skew, dedup, verify dispatch)

/**
 * iOS RelayEngine.receive (RelayEngine.swift:322-425).
 * @param verified called by the caller-supplied verifier: (frame) => {ok:true}|{ok:false, reason}
 */
export function iosPipeline(raw, nowSec, { seen = new Set(), verify = () => ({ ok: true }) } = {}) {
  const dec = iosDecode(raw);
  if (!dec.ok) return { verdict: 'drop:' + dec.reason, layer: 'decode' };
  const f = dec.frame;
  // :341-357 — LOC carries the symmetric +300 s grace, everything else is strict.
  if (f.type === TYPES.LOC ? nowSec > f.expiresAt + SPEC.clockSkewSec : nowSec > f.expiresAt) {
    return { verdict: 'drop:expired', layer: 'pipeline' };
  }
  // :353-357 — ONE skew constant for every type, HEATMAP included (iOS has no heatmap special case).
  if (f.createdAt > nowSec + SPEC.clockSkewSec) return { verdict: 'drop:clock_skew', layer: 'pipeline' };
  // :359-365
  if (seen.has(f.msgId.toString('hex'))) return { verdict: 'drop:duplicate', layer: 'pipeline' };
  // :368-425 verify dispatch: report family -> IssueReportCodec, heatmap -> HeatmapCodec, else keyStore
  const v = verify(f);
  if (!v.ok) return { verdict: 'drop:' + v.reason, layer: 'verify' };
  seen.add(f.msgId.toString('hex')); // :427 step 5
  const isForMe =
    (f.type === TYPES.BCAST && eq(f.dstId, SPEC.BROADCAST_ID)) || (f.type !== TYPES.BCAST && eq(f.dstId, OWN_ID));
  const canRelay =
    !DIRECT_ONLY.has(f.type) && f.hopCount < f.maxHops && !eq(f.dstId, OWN_ID) && !eq(f.srcId, OWN_ID) &&
    !f.hopTrace.some((h) => eq(h, OWN_ID));
  if (isForMe && canRelay) return { verdict: 'deliver_and_relay', layer: 'pipeline' };
  if (isForMe) return { verdict: 'deliver', layer: 'pipeline' };
  if (canRelay) return { verdict: 'relay', layer: 'pipeline' };
  return { verdict: 'drop:cannot_relay', layer: 'pipeline' };
}

/**
 * Android RelayEngine.onReceiveRaw (RelayEngine.kt:325-419).
 */
export function androidPipeline(raw, nowSec, { seen = new Set(), verify = () => ({ ok: true }) } = {}) {
  const dec = androidDecode(raw);
  if (!dec.ok) return { verdict: 'drop:' + dec.reason, layer: 'decode' };
  const f = dec.frame;
  // :331-332 LOC grace
  const grace = f.type === TYPES.LOC ? SPEC.clockSkewSec : 0;
  if (nowSec > f.expiresAt + grace) return { verdict: 'drop:expired', layer: 'pipeline' };
  // :335-338 — HEATMAP gets a 60 s grace, everything else 300 s. iOS has no such branch.
  const allowedSkew = f.bcastKind === BC_KINDS.HEATMAP ? 60 : SPEC.clockSkewSec;
  if (f.createdAt > nowSec + allowedSkew) return { verdict: 'drop:clock_skew', layer: 'pipeline' };
  // :340-352 direct-only: dst check, dedup LOOKUP only (no insert), deliver — never verified, never relayed
  if (DIRECT_ONLY.has(f.type)) {
    if (!eq(f.dstId, OWN_ID)) return { verdict: 'drop:hop_count', layer: 'pipeline' };
    if (seen.has(f.msgId.toString('hex'))) return { verdict: 'drop:duplicate', layer: 'pipeline' };
    return { verdict: 'deliver', layer: 'pipeline' };
  }
  // :354-359
  if (seen.has(f.msgId.toString('hex'))) return { verdict: 'drop:duplicate', layer: 'pipeline' };
  // :361-374
  const v = verify(f);
  if (!v.ok) return { verdict: 'drop:' + v.reason, layer: 'verify' };
  seen.add(f.msgId.toString('hex')); // :377 step 5
  const isForMe =
    (f.type === TYPES.BCAST && eq(f.dstId, SPEC.BROADCAST_ID)) || (f.type !== TYPES.BCAST && eq(f.dstId, OWN_ID));
  const canRelay =
    f.hopCount < f.maxHops && !eq(f.dstId, OWN_ID) && !eq(f.srcId, OWN_ID) && !f.hopTrace.some((h) => eq(h, OWN_ID));
  if (isForMe && canRelay) return { verdict: 'deliver_and_relay', layer: 'pipeline' };
  if (isForMe) return { verdict: 'deliver', layer: 'pipeline' };
  if (canRelay) return { verdict: 'relay', layer: 'pipeline' };
  return { verdict: 'drop:cannot_relay', layer: 'pipeline' };
}

/** The receiving phone's own user_id for the fixture corpus (fixtures/ble-v1.json `receiver_id`). */
export let OWN_ID = Buffer.alloc(8, 0x11);
export function setOwnId(hex) {
  OWN_ID = Buffer.from(hex, 'hex');
}
