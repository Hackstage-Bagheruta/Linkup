/**
 * RADAR-3 reference implementation (docs/spec/RADAR-3.md): friend GPS direction on the radar,
 * carried in the existing SPEC v1.3 `LOC` (0x04) frame, end-to-end encrypted between paired friends.
 *
 * Pure functions only; zero dependencies (node:crypto for X25519 / HKDF / AES-256-GCM).
 * iOS and Android must reproduce core/radar/traces/radar3_vectors.json exactly.
 */

import crypto from 'node:crypto';
// FIND-WARMTH (d4b9c76f): Find level by distance; implemented in warmth.mjs, re-exported here.
export * from './warmth.mjs';

export const RADAR3 = Object.freeze({
  frameType: 0x04,
  headerLen: 38,
  plaintextLen: 16,
  payloadLen: 44,
  ttlSec: 30, // LOC header ttl_sec used by RADAR-3 senders (SPEC allows 1..60)
  minTxIntervalSec: 5, // radar open on my side, or friend FLAG_REQ: at most one LOC per friend per 5 s
  proximityTxIntervalSec: 30, // #4230 proximity trigger (radar closed, friend nearby): one LOC per 30 s
  proximityWindowSec: 60, // friend counts as nearby until 60 s after its last BLE sighting
  reqWindowSec: 30, // after a FLAG_REQ, answer for 30 s
  cacheTtlSec: 45, // received fix kept in RAM for 45 s (local receive clock; covers the 30 s proximity cadence)
  ownFixMaxAgeSec: 10, // own GPS fix must be at most 10 s old to be sent or used
  stopWindowSec: 45, // on toggle OFF, send FLAG_STOP to friends that got coordinates in the last 45 s (= receiver TTL)
  netFixMaxAgeSec: 60, // NET-LOC: a mailbox fix is shown while created_at is at most 60 s old
  flagStop: 0x01,
  flagReq: 0x02,
  flagNoFix: 0x04,
  knownFlagsMask: 0x07,
  hkdfInfoPrefix: 'linkup-loc-v1',
});

// ---------------------------------------------------------------------------------------------
// Numbers

/** Half away from zero, like Swift `.rounded()` and Kotlin `Math.round` on |x|. */
export function roundHalfAway(x) {
  return Math.sign(x) * Math.floor(Math.abs(x) + 0.5);
}

/**
 * Degrees → `1e-7` deg, quantized to the nearest 100 (≈ 1.1 m), SPEC §5.3.
 * One rounding, exactly `round_half_away((deg * 1e7) / 100) * 100` in IEEE-754 doubles (same as LOW-1 iOS).
 */
export function quantizeE7(deg) {
  if (!Number.isFinite(deg)) throw new RangeError('coordinate not finite');
  const q = roundHalfAway((deg * 1e7) / 100) * 100;
  return q === 0 ? 0 : q; // no -0
}

/** Metres → decimetres: `0` when unknown (not finite or ≤ 0), else clamped to `1..65535`. */
export function accuracyDm(meters) {
  if (!Number.isFinite(meters) || meters <= 0) return 0;
  return Math.max(1, Math.min(65535, roundHalfAway(meters * 10)));
}

// ---------------------------------------------------------------------------------------------
// LOC plaintext (16 bytes, big-endian, SPEC §5.3 + RADAR-3 §3 flags)

/**
 * @param {{latE7:number, lonE7:number, accuracyDm:number, seq:number, flags:number}} p
 * @returns {Buffer}
 */
export function encodePlaintext(p) {
  const err = validatePlaintextFields(p);
  if (err) throw new RangeError(err);
  const b = Buffer.alloc(RADAR3.plaintextLen);
  b.writeInt32BE(p.latE7, 0);
  b.writeInt32BE(p.lonE7, 4);
  b.writeUInt16BE(p.accuracyDm, 8);
  b.writeUInt32BE(p.seq, 10);
  b.writeUInt8(p.flags, 14);
  b.writeUInt8(0, 15);
  return b;
}

/** @returns {{ok:true, value:object}|{ok:false, error:string}} */
export function decodePlaintext(buf) {
  if (buf.length !== RADAR3.plaintextLen) return { ok: false, error: 'plaintext_len' };
  const p = {
    latE7: buf.readInt32BE(0),
    lonE7: buf.readInt32BE(4),
    accuracyDm: buf.readUInt16BE(8),
    seq: buf.readUInt32BE(10),
    flags: buf.readUInt8(14),
  };
  const err = validatePlaintextFields(p);
  return err ? { ok: false, error: err } : { ok: true, value: p };
}

function validatePlaintextFields(p) {
  const { latE7, lonE7, accuracyDm: acc, seq, flags } = p;
  if (!Number.isInteger(flags) || flags < 0 || flags > 255) return 'flags_range';
  if ((flags & ~RADAR3.knownFlagsMask) !== 0) return 'unknown_flag';
  if (!Number.isInteger(seq) || seq < 1 || seq > 0xffffffff) return 'seq_range';
  if (!Number.isInteger(acc) || acc < 0 || acc > 65535) return 'accuracy_range';
  if (!Number.isInteger(latE7) || !Number.isInteger(lonE7)) return 'coord_type';
  const stop = (flags & RADAR3.flagStop) !== 0;
  const noFix = (flags & RADAR3.flagNoFix) !== 0;
  if (stop && flags !== RADAR3.flagStop) return 'stop_not_alone';
  if (stop || noFix) {
    if (latE7 !== 0 || lonE7 !== 0 || acc !== 0) return 'coords_with_stop_or_nofix';
    return null;
  }
  if (latE7 < -900000000 || latE7 > 900000000) return 'lat_range';
  if (lonE7 < -1800000000 || lonE7 > 1800000000) return 'lon_range';
  if (acc === 0) return 'accuracy_zero';
  return null;
}

// ---------------------------------------------------------------------------------------------
// Crypto (SPEC §7.3, unchanged)

function x25519Priv(privHex) {
  const d = Buffer.from(privHex, 'hex');
  // Derive the public key by importing as JWK requires x; use PKCS8 DER instead.
  const pkcs8 = Buffer.concat([Buffer.from('302e020100300506032b656e04220420', 'hex'), d]);
  return crypto.createPrivateKey({ key: pkcs8, format: 'der', type: 'pkcs8' });
}

function x25519Pub(pubHex) {
  const spki = Buffer.concat([Buffer.from('302a300506032b656e032100', 'hex'), Buffer.from(pubHex, 'hex')]);
  return crypto.createPublicKey({ key: spki, format: 'der', type: 'spki' });
}

export function x25519PublicHex(privHex) {
  const pub = crypto.createPublicKey(x25519Priv(privHex)).export({ format: 'der', type: 'spki' });
  return pub.subarray(pub.length - 32).toString('hex');
}

export function x25519Shared(myPrivHex, peerPubHex) {
  const s = crypto.diffieHellman({ privateKey: x25519Priv(myPrivHex), publicKey: x25519Pub(peerPubHex) });
  if (s.every((v) => v === 0)) throw new RangeError('all-zero shared secret');
  return s;
}

/** Directional key for frames src → dst. Returns {key, fp, salt, info}. */
export function deriveLocKey(shared, srcIdHex, dstIdHex) {
  const src = Buffer.from(srcIdHex, 'hex');
  const dst = Buffer.from(dstIdHex, 'hex');
  const [lo, hi] = Buffer.compare(src, dst) <= 0 ? [src, dst] : [dst, src];
  const salt = Buffer.concat([lo, hi]);
  const info = Buffer.concat([Buffer.from(RADAR3.hkdfInfoPrefix, 'ascii'), src, dst]);
  const key = Buffer.from(crypto.hkdfSync('sha256', shared, salt, info, 32));
  const fp = crypto.createHash('sha256').update(key).digest().subarray(0, 8);
  return { key, fp, salt, info };
}

/** 38-byte LOC header (the AAD). */
export function locHeader({ msgIdHex, createdAt, ttlSec = RADAR3.ttlSec, srcIdHex, dstIdHex }) {
  const h = Buffer.alloc(RADAR3.headerLen);
  h.writeUInt8(1, 0); // version
  h.writeUInt8(RADAR3.frameType, 1);
  h.writeUInt8(0, 2); // flags
  h.writeUInt8(0, 3); // hop_count
  h.writeUInt8(0, 4); // max_hops
  h.writeUInt8(0, 5); // reserved
  Buffer.from(msgIdHex, 'hex').copy(h, 6);
  h.writeUInt32BE(createdAt, 14);
  h.writeUInt16BE(ttlSec, 18);
  Buffer.from(srcIdHex, 'hex').copy(h, 20);
  Buffer.from(dstIdHex, 'hex').copy(h, 28);
  h.writeUInt16BE(RADAR3.payloadLen, 36);
  return h;
}

export function sealLoc({ key, header, plaintext, nonce }) {
  const c = crypto.createCipheriv('aes-256-gcm', key, nonce);
  c.setAAD(header);
  const ct = Buffer.concat([c.update(plaintext), c.final()]);
  const tag = c.getAuthTag();
  return { ciphertext: ct, tag, frame: Buffer.concat([header, nonce, ct, tag]) };
}

/** @returns {{ok:true, plaintext:Buffer}|{ok:false, error:string}} */
export function openLoc({ key, frame }) {
  if (frame.length !== RADAR3.headerLen + RADAR3.payloadLen) return { ok: false, error: 'frame_len' };
  const header = frame.subarray(0, RADAR3.headerLen);
  const nonce = frame.subarray(38, 50);
  const ct = frame.subarray(50, 66);
  const tag = frame.subarray(66, 82);
  try {
    const d = crypto.createDecipheriv('aes-256-gcm', key, nonce);
    d.setAAD(header);
    d.setAuthTag(tag);
    return { ok: true, plaintext: Buffer.concat([d.update(ct), d.final()]) };
  } catch {
    return { ok: false, error: 'aead' };
  }
}

// ---------------------------------------------------------------------------------------------
// Sender policy (RADAR-3 §4). Pure decision per friend per tick.

/**
 * RADAR-3 sender, with the #4230 automatic proximity trigger.
 * @param {object} s
 * @param {number} s.now                  seconds
 * @param {boolean} s.sharingEnabled      Settings toggle "Share my position with friends nearby" (default OFF)
 * @param {boolean} s.radarOpen           radar screen visible on THIS phone
 * @param {boolean} s.appForeground       app in the foreground
 * @param {boolean} s.backgroundLocation  iOS: location permission valid in the background ("Always"); Android: FGS running
 * @param {boolean} s.friendHasKey        friend paired with an authenticated xpk (LOW-2 v=2 / SAS)
 * @param {number|null} s.friendSeenAgo   seconds since the friend's last BLE sighting (null = never)
 * @param {number|null} s.lastTxAt        last LOC we sent to this friend (any flags)
 * @param {number|null} s.reqUntil        friend's FLAG_REQ answer window end
 * @param {number|null} [s.lastReqAt]     when this friend last sent us FLAG_REQ (Find mode: 2 s)
 * @param {{age:number, accuracyM:number}|null} s.ownFix
 * @returns {{send:false, reason:string}|{send:true, flags:number, coords:boolean, intervalSec:number}}
 */
export function senderDecision(s) {
  if (!s.friendHasKey) return { send: false, reason: 'no_key' };
  if (s.friendSeenAgo == null || s.friendSeenAgo < 0 || s.friendSeenAgo > RADAR3.proximityWindowSec) {
    return { send: false, reason: 'out_of_range' };
  }
  if (!s.appForeground && !s.backgroundLocation) return { send: false, reason: 'background' };
  const requested = s.reqUntil != null && s.now < s.reqUntil;
  // RADAR-6 (§Find, no wire change): the finder repeats FLAG_REQ every 2 s; while its last REQ is
  // <= 3 s old this phone answers on a 2 s floor instead of the 5 s radar-open cadence.
  const findActive = s.lastReqAt != null && s.now - s.lastReqAt >= 0 &&
    s.now - s.lastReqAt <= RADAR6.findReqMaxAgeSec;
  const fast = s.radarOpen || requested;
  const fixOk =
    s.ownFix != null &&
    s.ownFix.age >= 0 &&
    s.ownFix.age <= RADAR3.ownFixMaxAgeSec &&
    Number.isFinite(s.ownFix.accuracyM) &&
    s.ownFix.accuracyM > 0;
  // What would be sent: coordinates (sharing ON + fresh fix), else a request when my radar is open.
  let flags;
  let coords;
  if (s.sharingEnabled && fixOk) {
    flags = s.radarOpen ? RADAR3.flagReq : 0;
    coords = true;
  } else if (s.radarOpen) {
    flags = RADAR3.flagReq | RADAR3.flagNoFix;
    coords = false;
  } else {
    return { send: false, reason: s.sharingEnabled ? 'no_fix' : 'sharing_off' };
  }
  const intervalSec = findActive
    ? RADAR6.findMinTxIntervalSec
    : fast
      ? RADAR3.minTxIntervalSec
      : RADAR3.proximityTxIntervalSec;
  // Symmetric window: a clock that went back does not block sending for longer than one interval.
  if (s.lastTxAt != null && Math.abs(s.now - s.lastTxAt) < intervalSec) return { send: false, reason: 'rate' };
  return { send: true, flags, coords, intervalSec };
}

/** On sharing toggle ON → OFF: friends that must get one FLAG_STOP now. */
export function stopTargets({ now, friends }) {
  return friends
    .filter(
      (f) =>
        f.hasKey &&
        f.seenAgo != null &&
        f.seenAgo <= RADAR3.proximityWindowSec &&
        f.lastCoordsTxAt != null &&
        now - f.lastCoordsTxAt <= RADAR3.stopWindowSec,
    )
    .map((f) => f.id);
}

// ---------------------------------------------------------------------------------------------
// Receiver cache (RADAR-3 §5). RAM only, local receive clock.

/**
 * Applies one decrypted, replay-checked plaintext. Returns the new per-friend entry.
 * entry = {fix: {lat, lon, accuracyM, rxAt}|null, reqUntil: number|null}
 */
export function applyReceived(entry, p, now) {
  const e = { fix: entry?.fix ?? null, reqUntil: entry?.reqUntil ?? null };
  if (p.flags === RADAR3.flagStop) return { fix: null, reqUntil: null };
  if ((p.flags & RADAR3.flagReq) !== 0) e.reqUntil = now + RADAR3.reqWindowSec;
  if ((p.flags & RADAR3.flagNoFix) === 0) {
    e.fix = { lat: p.latE7 / 1e7, lon: p.lonE7 / 1e7, accuracyM: p.accuracyDm / 10, rxAt: now };
  }
  return e;
}

export function cachedFix(entry, now) {
  const f = entry?.fix;
  if (!f) return null;
  return now - f.rxAt <= RADAR3.cacheTtlSec ? f : null;
}

// ---------------------------------------------------------------------------------------------
// Radar plot (parity with iOS RadarDirectionMath.evaluate on main)

const R = 6371000;
const rad = (d) => (d * Math.PI) / 180;

export function normalizeDegrees(d) {
  if (!Number.isFinite(d)) return 0;
  const rem = d % 360;
  const pos = rem < 0 ? rem + 360 : rem;
  return pos >= 360 || pos === 0 ? 0 : pos;
}

export function haversineMeters(lat1, lon1, lat2, lon2) {
  const dPhi = rad(lat2 - lat1);
  const dLam = rad(lon2 - lon1);
  const a = Math.sin(dPhi / 2) ** 2 + Math.cos(rad(lat1)) * Math.cos(rad(lat2)) * Math.sin(dLam / 2) ** 2;
  return R * 2 * Math.atan2(Math.sqrt(Math.max(0, a)), Math.sqrt(Math.max(0, 1 - a)));
}

export function initialBearingDegrees(lat1, lon1, lat2, lon2) {
  const p1 = rad(lat1);
  const p2 = rad(lat2);
  const dl = rad(lon2 - lon1);
  const y = Math.sin(dl) * Math.cos(p2);
  const x = Math.cos(p1) * Math.sin(p2) - Math.sin(p1) * Math.cos(p2) * Math.cos(dl);
  return normalizeDegrees((Math.atan2(y, x) * 180) / Math.PI);
}

/**
 * r5 (#4682): combined = self + peer accuracy.
 * dist > 2 × combined → 'precise'; combined < dist ≤ 2 × combined → 'approximate' (dot + uncertainty wedge, "~");
 * dist ≤ combined (or invalid input) → 'none' (distance ring, no direction).
 */
export function gpsPrecision(selfAcc, peerAcc, dist) {
  if (![selfAcc, peerAcc, dist].every(Number.isFinite)) return 'none';
  if (selfAcc <= 0 || peerAcc <= 0 || dist <= 0) return 'none';
  const combined = selfAcc + peerAcc;
  if (dist <= combined) return 'none';
  return dist > 2 * combined ? 'precise' : 'approximate';
}

/** Half-angle (degrees) of the uncertainty wedge: asin(combined / dist), 90 when dist ≤ combined. */
export function uncertaintyDegrees(selfAcc, peerAcc, dist) {
  const r = (selfAcc + peerAcc) / dist;
  return r >= 1 ? 90 : (Math.asin(r) * 180) / Math.PI;
}

export function isGpsReliable(selfAcc, peerAcc, dist) {
  return gpsPrecision(selfAcc, peerAcc, dist) !== 'none';
}

/**
 * Chooses the radar direction source for one friend:
 * fresh UWB > BLE GPS (both fixes fresh) > NET GPS (NET-LOC §NET, created_at age ≤ 60 s) > RSSI ring.
 * `netFix` = {lat, lon, accuracyM, createdAt, rxAt} from the friend's mailbox, or null.
 * @returns {{kind:'bearing', source:'uwb'|'gps'|'net', absolute:number, relative:number, distance:number, ageSec?:number}
 *          |{kind:'ring', source:'gps'|'net'|'rssi', distance:number, ageSec?:number}}
 */
export function radarPlot({ now, headingDeg, uwb, ownFix, entry, netFix = null, rssiDistanceM }) {
  if (uwb && Number.isFinite(uwb.bearingDeg) && Number.isFinite(uwb.distanceM) && uwb.distanceM >= 0) {
    const absolute = normalizeDegrees(uwb.bearingDeg);
    return { kind: 'bearing', source: 'uwb', absolute, relative: normalizeDegrees(absolute - headingDeg), distance: uwb.distanceM };
  }
  const ownOk = ownFix && ownFix.age >= 0 && ownFix.age <= RADAR3.ownFixMaxAgeSec;
  const gpsPlot = (peer, source, extra) => {
    const distance = haversineMeters(ownFix.lat, ownFix.lon, peer.lat, peer.lon);
    const precision = gpsPrecision(ownFix.accuracyM, peer.accuracyM, distance);
    if (precision === 'none') {
      return { kind: 'ring', source, distance: Number.isFinite(distance) ? Math.max(0, distance) : 0, ...extra };
    }
    const absolute = initialBearingDegrees(ownFix.lat, ownFix.lon, peer.lat, peer.lon);
    const uncertaintyDeg = uncertaintyDegrees(ownFix.accuracyM, peer.accuracyM, distance);
    return { kind: 'bearing', source, absolute, relative: normalizeDegrees(absolute - headingDeg), distance, precision, uncertaintyDeg, ...extra };
  };
  const peer = cachedFix(entry, now);
  if (peer && ownOk) return gpsPlot(peer, 'gps', {});
  if (netFix && ownOk) {
    // Shown while BOTH the sender's created_at and our local receive time are at most 60 s old, so a
    // sender clock up to +300 s ahead cannot keep a fix on screen longer than 60 s.
    const ageSec = Math.max(0, now - netFix.createdAt);
    const rxAge = netFix.rxAt == null ? 0 : now - netFix.rxAt;
    if (ageSec <= RADAR3.netFixMaxAgeSec && rxAge <= RADAR3.netFixMaxAgeSec) return gpsPlot(netFix, 'net', { ageSec });
  }
  const d = Number.isFinite(rssiDistanceM) ? Math.max(0, rssiDistanceM) : 0;
  return { kind: 'ring', source: 'rssi', distance: d };
}

// ---------------------------------------------------------------------------------------------
// RADAR-6 r6 (#P0, human lead 2026-12-13): a friend with a GPS fix is ALWAYS a point with a
// translucent uncertainty halo around the POINT. Replaces the r5 ring/wedge for GPS.

export const RADAR6 = Object.freeze({
  /** Weighted-fix window for smoothing (s). */
  smoothWindowSec: 10,
  /** A jump larger than this many accuracies means "moving": reset the history. */
  resetJumpFactor: 3,
  /** Radar zoom levels (m), nearest containing the closest friend. */
  rangesM: Object.freeze([25, 50, 100, 250]),
  /** BLE LOC fix TTL (s) — the caller also gates NET at 60 s. */
  peerFixTtlSec: 45,
  /** Find mode (§Find, no wire change): last FLAG_REQ <= 3 s old → answer every 2 s. */
  findReqMaxAgeSec: 3,
  findMinTxIntervalSec: 2,
  /** RSSI at most this old (s, finder clock) may contradict GPS (LOC-FAR 6db53ab1). */
  closeRssiMaxAgeSec: 10,
  /**
   * RADAR-PRECISION F1 (5151407c): RSSI as a PHYSICAL UPPER BOUND on distance, replacing LOC-FAR's single
   * -65 dBm cut. dMax(r) = 10^((tx - r + margin) / (10 nMin)): tx at 1 m, the lowest path-loss exponent
   * seen indoors (corridor waveguide) and a constructive-multipath margin. -75 dBm -> ~24 m.
   * N2: tx -59 is deliberately NOT the per-platform CAL-2 tx (Android -56, iOS -60). It is a bound, not an
   * estimate: the +6 dB margin covers the whole tx spread (a -56 Android sender is 3 dB inside it) plus
   * multipath, so the bound never needs the peer platform and does not move when CAL-2 is recalibrated.
   */
  rssiBoundTxDbm: -59,
  rssiBoundNMin: 1.6,
  rssiBoundMarginDb: 6,
  /** Hysteresis: enter "RSSI contradicts GPS" after this many consecutive contradicted ticks ... */
  contradictEnterTicks: 2,
  /** ... and leave it only after this many seconds without a contradiction. */
  contradictExitSec: 10,
  /** F2: a GPS bearing is shown only when both (smoothed) accuracies are at most this (m) ... */
  bearingMaxAccuracyM: 20,
  /** ... and the compass heading accuracy is within 0..this (deg). */
  compassMaxAccuracyDeg: 45,
  /** F3: an RSSI distance below this (m) is never printed as a number ("close by"). */
  rssiNumberMinM: 5,
});

/**
 * Smooths a fix history into one weighted position (r6 §3).
 * `fixes` = [{lat, lon, accuracyM, at}] with `at` in local seconds; only the last 10 s are used.
 * Weight = 1/acc^2. A jump > 3 × the incoming accuracy, measured against the PREVIOUS ACCEPTED fix
 * (not the running mean), resets the history (the friend is moving); fixes discarded by a reset do not
 * count towards `samples`.
 * The 10 s window applies to the HISTORY: the newest fix always counts while it is within `maxAgeSec`
 * (45 s for a BLE peer, 60 s for NET, 10 s for our own fix), so a 30 s proximity-cadence fix never
 * flickers into the no-GPS list.
 * @param {{maxAgeSec?:number, windowSec?:number}} [opts]
 * @returns {{lat:number, lon:number, accuracyM:number, samples:number, reset:boolean}|null}
 */
export function smoothFixes(fixes, nowSec, opts = {}) {
  if (!Array.isArray(fixes)) return null;
  const maxAgeSec = Number.isFinite(opts.maxAgeSec) ? opts.maxAgeSec : RADAR6.peerFixTtlSec;
  const windowSec = Number.isFinite(opts.windowSec) ? opts.windowSec : RADAR6.smoothWindowSec;
  const usable = fixes
    .filter((f) => f && Number.isFinite(f.lat) && Number.isFinite(f.lon) &&
      Number.isFinite(f.accuracyM) && f.accuracyM > 0 && Number.isFinite(f.at))
    .filter((f) => {
      const age = nowSec - f.at;
      return age >= -windowSec && age <= maxAgeSec;
    })
    .sort((a, b) => a.at - b.at);
  if (usable.length === 0) return null;

  // Only fixes from the last `windowSec` before the newest one are averaged; the newest is the anchor.
  const latestAt = usable[usable.length - 1].at;
  const recent = usable.filter((f) => f.at >= latestAt - windowSec);

  let sumW = 0;
  let sumLat = 0;
  let sumLon = 0;
  let samples = 0;
  let reset = false;
  let anchor = null; // previous ACCEPTED fix, not the running weighted mean
  for (const f of recent) {
    if (anchor) {
      const jump = haversineMeters(anchor.lat, anchor.lon, f.lat, f.lon);
      if (jump > RADAR6.resetJumpFactor * f.accuracyM) {
        sumW = 0;
        sumLat = 0;
        sumLon = 0;
        samples = 0;
        reset = true;
      }
    }
    const w = 1 / (f.accuracyM * f.accuracyM);
    sumW += w;
    sumLat += w * f.lat;
    sumLon += w * f.lon;
    samples += 1;
    anchor = f;
  }
  if (!(sumW > 0)) return null;
  // GPS errors over 10 s are strongly correlated, so 1/sqrt(sumW) is overconfident: keep the newest
  // fix's accuracy as the systematic-error floor (5 × 10 m stays 10 m, not 4.5 m).
  const accuracyM = Math.max(1 / Math.sqrt(sumW), recent[recent.length - 1].accuracyM);
  return {
    lat: sumLat / sumW,
    lon: sumLon / sumW,
    accuracyM,
    samples,
    reset,
  };
}

/** r6 §5: nearest radar range (25/50/100/250 m) that contains the closest keyed friend. */
export function pickRangeM(closestDistanceM) {
  if (!Number.isFinite(closestDistanceM) || closestDistanceM <= 0) return RADAR6.rangesM[0];
  for (const r of RADAR6.rangesM) {
    if (closestDistanceM <= r) return r;
  }
  return RADAR6.rangesM[RADAR6.rangesM.length - 1];
}

/** Newest usable `at` in a fix history, or null when the history has no timestamped fix. */
function newestFixAt(history) {
  if (!Array.isArray(history)) return null;
  let newest = null;
  for (const f of history) {
    if (f && Number.isFinite(f.at) && (newest == null || f.at > newest)) newest = f.at;
  }
  return newest;
}

function r6Label(distance, halo) {
  if (distance > 2 * halo) return { kind: 'exact', label: `${Math.round(distance)} m` };
  if (distance > halo) return { kind: 'approx', label: `~${Math.round(distance)} m` };
  // F3: the halo is an uncertainty, not a distance: never print it as "close by (~25 m)".
  return { kind: 'close', label: 'close by' };
}

/** F3: RSSI distance label: unknown or < 5 m -> "close by" (no false "~1 m"), else "~N m". */
function rssiLabel(d) {
  if (d == null || d < RADAR6.rssiNumberMinM) return { kind: 'close', label: 'close by' };
  return { kind: 'approx', label: `~${Math.round(d)} m` };
}

/** F1: largest distance (m) physically compatible with this RSSI; NaN when the RSSI is not finite. */
export function rssiUpperBoundM(rssiDbm) {
  if (!Number.isFinite(rssiDbm)) return NaN;
  return 10 ** ((RADAR6.rssiBoundTxDbm - rssiDbm + RADAR6.rssiBoundMarginDb) / (10 * RADAR6.rssiBoundNMin));
}

/** F1 (instantaneous): a fresh RSSI (0..10 s) whose upper bound is below the GPS distance. */
export function rssiContradictsGps(gpsDistanceM, rssiDbm, rssiAgeSec) {
  return Number.isFinite(gpsDistanceM) && Number.isFinite(rssiAgeSec) &&
    rssiAgeSec >= 0 && rssiAgeSec <= RADAR6.closeRssiMaxAgeSec &&
    gpsDistanceM > rssiUpperBoundM(rssiDbm);
}

/** F1 hysteresis state per friend (RAM only). */
export function newRssiContradictionState() {
  return { active: false, streak: 0, lastAt: null };
}

/**
 * F1 hysteresis, one call per radar tick per friend: enter after `contradictEnterTicks` consecutive
 * contradicted ticks; stay while the last contradiction is at most `contradictExitSec` old.
 */
export function rssiContradictionStep(state, { now, contradicted }) {
  const s = state ?? newRssiContradictionState();
  if (contradicted) {
    const streak = s.streak + 1;
    return { active: s.active || streak >= RADAR6.contradictEnterTicks, streak, lastAt: now };
  }
  const active = s.active && s.lastAt != null && now - s.lastAt <= RADAR6.contradictExitSec;
  return { active, streak: 0, lastAt: active ? s.lastAt : null };
}

/** F2: compass usable for a bearing: unknown (null) counts as usable; else 0..45 deg. */
function compassOk(headingAccuracyDeg) {
  if (headingAccuracyDeg == null) return true;
  return Number.isFinite(headingAccuracyDeg) && headingAccuracyDeg >= 0 &&
    headingAccuracyDeg <= RADAR6.compassMaxAccuracyDeg;
}

/**
 * LOC-FAR (6db53ab1) LOG-v1 `radar_plot` buckets: field proof without coordinates. Upper bounds are
 * inclusive (`<=`); a value above the last bound is the last label. Not finite / null → 'none'.
 */
export const RADAR_PLOT_LOG = Object.freeze({
  /** halo / GPS distance (m) */
  meterBounds: [2, 5, 10, 20, 50, 100, 250],
  meterLabels: ['le2', 'le5', 'le10', 'le20', 'le50', 'le100', 'le250', 'gt250'],
  /** Kalman RSSI (dBm), lower bounds strict (`>`): strongest first */
  rssiBounds: [-55, -65, -75],
  rssiLabels: ['gt55', 'gt65', 'gt75', 'le75'],
  /** at most one record per friend per this many seconds, unless the bucket tuple changes */
  minIntervalSec: 30,
  /**
   * LOG-RADAR-FIELDS (7364ffd4): only these keys count as "the detail changed" for the 30 s throttle; the
   * field-check keys added later (accuracy, range, drawn radius, bearing angle) ride along but never force
   * an extra record, so a walking friend does not flood the log.
   */
  triggerKeys: Object.freeze(['halo_b', 'gps_dist_b', 'rssi_b', 'label', 'rssi_override', 'bearing']),
  /** bearing buckets (radar_plot `bearing_b` / `truth_bearing_b`, turn_capture estimates): nearest N degrees */
  bearingStepDeg: 10,
  /** turn_capture heading sectors (degrees) */
  headingSectorDeg: 30,
  /** turn_capture RSSI buckets: floor to N dB */
  rssiStepDb: 2,
});

export function meterBucket(m) {
  if (!Number.isFinite(m) || m < 0) return 'none';
  const i = RADAR_PLOT_LOG.meterBounds.findIndex((b) => m <= b);
  return RADAR_PLOT_LOG.meterLabels[i < 0 ? RADAR_PLOT_LOG.meterLabels.length - 1 : i];
}

export function rssiBucket(dbm) {
  if (!Number.isFinite(dbm)) return 'none';
  const i = RADAR_PLOT_LOG.rssiBounds.findIndex((b) => dbm > b);
  return RADAR_PLOT_LOG.rssiLabels[i < 0 ? RADAR_PLOT_LOG.rssiLabels.length - 1 : i];
}

/** Nearest `bearingStepDeg` (0..350), e.g. 'b120'; not finite → 'none'. Never a position, only an angle. */
export function bearingBucket(deg) {
  if (!Number.isFinite(deg)) return 'none';
  const step = RADAR_PLOT_LOG.bearingStepDeg;
  const b = ((Math.round(deg / step) * step) % 360 + 360) % 360;
  return `b${b}`;
}

/** Auto-zoom range (one of `RADAR6.rangesM`) as 'r25' / 'r50' / 'r100' / 'r250'; anything else → 'none'. */
export function rangeBucket(rangeM) {
  return RADAR6.rangesM.includes(rangeM) ? `r${rangeM}` : 'none';
}

/**
 * Where the point was DRAWN, as a fraction of the plot radius rounded to 0.1 ('f0.0' … 'f1.0'; a clamped
 * point is 'f1.0'). 'unplaced' when the bearing is unknown (F2: drawn on the centre "direction unknown"
 * marker, not at a radius); 'none' without a valid range. With `range_b` it gives the drawn distance, to
 * compare with `label` / `gps_dist_b` (field check FC-3).
 */
export function plottedRadiusBucket(plot) {
  if (plot.bearingKnown !== true) return 'unplaced';
  if (!Number.isFinite(plot.rangeM) || plot.rangeM <= 0 || !Number.isFinite(plot.distanceM)) return 'none';
  const f = Math.min(1, Math.max(0, plot.distanceM / plot.rangeM));
  return `f${(Math.round(f * 10) / 10).toFixed(1)}`;
}

/**
 * LOG-v1 `radar_plot` detail for one r6 point (never coordinates): halo, GPS distance and RSSI buckets,
 * the label kind shown and whether the RSSI override fired. `rssiDbm` is passed only when fresh (≤ 10 s).
 *
 * LOG-RADAR-FIELDS (7364ffd4, additive): `own_acc_b` / `peer_acc_b` (smoothed accuracies, metre buckets),
 * `range_b`, `plotted_r_b`, `bearing_b` (the drawn GPS bearing, 'none' when not shown) and, only when the
 * caller knows it from the field protocol sheet, `truth_bearing_b` — absent means unknown, never 0°.
 * @param {object} plot `plotR6` / `plotR6Fused` point
 * @param {number|null} rssiDbm fresh Kalman RSSI or null
 * @param {{truthBearingDeg?: number|null}} [opts]
 */
export function radarPlotLogDetail(plot, rssiDbm, opts = {}) {
  const detail = {
    halo_b: meterBucket(plot.haloM),
    gps_dist_b: meterBucket(plot.trueDistanceM),
    rssi_b: rssiBucket(rssiDbm),
    label: plot.labelKind,
    rssi_override: plot.rssiOverride === true,
    bearing: plot.bearingKnown === true,
    own_acc_b: meterBucket(plot.own?.accuracyM),
    peer_acc_b: meterBucket(plot.peer?.accuracyM),
    range_b: rangeBucket(plot.rangeM),
    plotted_r_b: plottedRadiusBucket(plot),
    bearing_b: plot.bearingKnown === true ? bearingBucket(plot.bearingDeg) : 'none',
  };
  if (Number.isFinite(opts?.truthBearingDeg)) detail.truth_bearing_b = bearingBucket(opts.truthBearingDeg);
  return detail;
}

/** The throttle's change key: the `triggerKeys` subset of a `radar_plot` detail, as one stable string. */
export function radarPlotLogTrigger(detail) {
  return RADAR_PLOT_LOG.triggerKeys.map((k) => `${k}=${detail[k]}`).join('|');
}

/** turn_capture RSSI bucket: floor to `rssiStepDb`, e.g. -67.4 → 'm68'; not finite → 'none'. */
export function turnRssiBucket(dbm) {
  if (!Number.isFinite(dbm)) return 'none';
  const step = RADAR_PLOT_LOG.rssiStepDb;
  const v = Math.floor(dbm / step) * step;
  return v < 0 ? `m${-v}` : `p${v}`;
}

/**
 * LOG-v1 `turn_capture` detail (LOG-RADAR-FIELDS, field check FC-4), one record per finished Turn 360°.
 * The heading/RSSI pairs are summarised per 30° heading sector (index i = headings [30i, 30i+30)):
 * `sector_n` sample counts, `raw_b` / `filt_b` medians of the raw advert RSSI and of the CAL-2 filtered
 * RSSI (2 dB buckets, 'none' for an empty sector). `est_bearing_b` / `spread_b` from the estimator
 * ('none' when it returned no estimate); `truth_bearing_b` only when known from the field sheet.
 * Never coordinates, never peer addresses.
 * @param {{samples: Array<{headingDeg:number, rssiRaw:number, rssiFiltered?:number|null}>,
 *          estimate: {bearingDeg:number, spreadDeg:number}|null, truthBearingDeg?: number|null}} a
 */
export function turnCaptureLogDetail({ samples, estimate, truthBearingDeg = null }) {
  const width = RADAR_PLOT_LOG.headingSectorDeg;
  const count = Math.round(360 / width);
  const raw = Array.from({ length: count }, () => []);
  const filt = Array.from({ length: count }, () => []);
  let n = 0;
  for (const s of Array.isArray(samples) ? samples : []) {
    if (!s || !Number.isFinite(s.headingDeg) || !Number.isFinite(s.rssiRaw)) continue;
    const h = ((s.headingDeg % 360) + 360) % 360;
    const i = Math.min(count - 1, Math.floor(h / width));
    raw[i].push(s.rssiRaw);
    if (Number.isFinite(s.rssiFiltered)) filt[i].push(s.rssiFiltered);
    n += 1;
  }
  const med = (a) => {
    if (a.length === 0) return NaN;
    const b = [...a].sort((x, y) => x - y);
    const m = b.length >> 1;
    return b.length % 2 ? b[m] : (b[m - 1] + b[m]) / 2;
  };
  const detail = {
    n,
    sector_n: raw.map((a) => String(a.length)),
    raw_b: raw.map((a) => turnRssiBucket(med(a))),
    filt_b: filt.map((a) => turnRssiBucket(med(a))),
    est_bearing_b: estimate ? bearingBucket(estimate.bearingDeg) : 'none',
    spread_b: estimate && Number.isFinite(estimate.spreadDeg) ? `s${Math.round(estimate.spreadDeg / RADAR_PLOT_LOG.bearingStepDeg) * RADAR_PLOT_LOG.bearingStepDeg}` : 'none',
  };
  if (Number.isFinite(truthBearingDeg)) detail.truth_bearing_b = bearingBucket(truthBearingDeg);
  return detail;
}


/**
 * r6 (§1/§2/§4/§5): friend as a POINT with a halo of radius u = sqrt(own_acc^2 + peer_acc^2)
 * around the point, or a "Nearby, no direction" list entry when there is no GPS fix.
 *
 * @param {object} s
 * @param {number} s.now local seconds
 * @param {{lat,lon,accuracyM,age}|null} s.own current own fix (age ≤ 10 s, else no GPS)
 * @param {{lat,lon,accuracyM,rxAt?}|null} s.peer current peer fix; `rxAt` missing falls back to the newest
 *   `peerHistory.at` and is rejected if that is missing too (caller enforces 45 s BLE / 60 s NET)
 * @param {Array} [s.ownHistory] [{lat,lon,accuracyM,at}]
 * @param {Array} [s.peerHistory] [{lat,lon,accuracyM,at}]
 * @param {number|null} [s.rssiDistanceM] fallback distance for the no-GPS list
 * @param {number|null} [s.rangeM] current radar range (auto-zoom); clamps the point to the rim
 * @param {number|null} [s.rssiDbm] Kalman-smoothed BLE RSSI of this friend (dBm), or null
 * @param {number|null} [s.rssiAgeSec] age of that RSSI (s); RSSI older than 10 s is ignored
 * @param {boolean|null} [s.rssiContradicted] F1 hysteresis output (`rssiContradictionStep(...).active`);
 *   null -> the instantaneous rule `rssiContradictsGps`
 * @param {number|null} [s.headingAccuracyDeg] F2 compass accuracy (deg); null = unknown, treated as usable
 *
 * RADAR-PRECISION (5151407c, human lead approved; amends the r6 rule "a GPS friend is ALWAYS a point at
 * the GPS bearing"): the point always carries `bearingKnown`. It is true only when d > 2u, both smoothed
 * accuracies <= 20 m, the RSSI does not contradict the GPS and the compass is usable; otherwise the UI
 * draws the friend on the "direction unknown" marker at the centre and Find shows no arrow.
 * @returns {{kind:'point', source:'gps', bearingDeg:number, distanceM:number, trueDistanceM:number,
 *            haloM:number, label:string, labelKind:'exact'|'approx'|'close', clamped:boolean,
 *            rangeM:number|null, own:object, peer:object}
 *          |{kind:'list', source:'rssi', distanceM:number|null, label:string}}
 */
export function plotR6({ now, own, peer, ownHistory = [], peerHistory = [], rssiDistanceM = null, rangeM = null, peerMaxAgeSec = RADAR6.peerFixTtlSec, rssiDbm = null, rssiAgeSec = null, rssiContradicted = null, headingAccuracyDeg = null }) {
  const ownOk = own && Number.isFinite(own.lat) && Number.isFinite(own.lon) &&
    Number.isFinite(own.accuracyM) && own.accuracyM > 0 && Number.isFinite(own.age) &&
    own.age >= 0 && own.age <= RADAR3.ownFixMaxAgeSec;
  // A peer fix with no rxAt must still AGE: use the newest history stamp, else reject the fix. Falling
  // back to `now` would keep a timestamp-less fix on the radar for ever.
  const peerAt = peer
    ? (Number.isFinite(peer.rxAt) ? peer.rxAt : newestFixAt(peerHistory))
    : null;
  const peerOk = peer && Number.isFinite(peer.lat) && Number.isFinite(peer.lon) &&
    Number.isFinite(peer.accuracyM) && peer.accuracyM > 0 &&
    peerAt != null && now - peerAt >= -RADAR6.smoothWindowSec && now - peerAt <= peerMaxAgeSec;

  if (ownOk && peerOk) {
    const ownFixes = [...ownHistory, { lat: own.lat, lon: own.lon, accuracyM: own.accuracyM, at: now - own.age }];
    const peerFixes = [...peerHistory, {
      lat: peer.lat,
      lon: peer.lon,
      accuracyM: peer.accuracyM,
      at: peerAt,
    }];
    const smOwn = smoothFixes(ownFixes, now, { maxAgeSec: RADAR3.ownFixMaxAgeSec });
    const smPeer = smoothFixes(peerFixes, now, { maxAgeSec: peerMaxAgeSec });
    if (smOwn && smPeer) {
      const trueDistanceM = haversineMeters(smOwn.lat, smOwn.lon, smPeer.lat, smPeer.lon);
      const bearingDeg = initialBearingDegrees(smOwn.lat, smOwn.lon, smPeer.lat, smPeer.lon);
      const haloM = Math.sqrt(smOwn.accuracyM * smOwn.accuracyM + smPeer.accuracyM * smPeer.accuracyM);
      const contradicted = typeof rssiContradicted === 'boolean'
        ? rssiContradicted
        : rssiContradictsGps(trueDistanceM, rssiDbm, rssiAgeSec);
      if (contradicted) {
        // LOC-FAR + F1: an indoor GPS can be confidently wrong by 100+ m; the BLE signal bounds the distance.
        // Distance = the RSSI estimate (0 when unknown), never at the rim; no bearing (F2).
        const d = Number.isFinite(rssiDistanceM) ? Math.max(0, rssiDistanceM) : null;
        const { kind, label } = rssiLabel(d);
        return {
          kind: 'point',
          source: 'gps',
          bearingDeg,
          bearingKnown: false,
          distanceM: d ?? 0,
          trueDistanceM,
          haloM,
          label,
          labelKind: kind,
          clamped: false,
          rangeM: Number.isFinite(rangeM) ? rangeM : null,
          rssiOverride: true,
          own: smOwn,
          peer: smPeer,
        };
      }
      const { kind, label } = r6Label(trueDistanceM, haloM);
      const clamp = Number.isFinite(rangeM) && rangeM > 0 && trueDistanceM > rangeM;
      const bearingKnown = trueDistanceM > 2 * haloM &&
        smOwn.accuracyM <= RADAR6.bearingMaxAccuracyM && smPeer.accuracyM <= RADAR6.bearingMaxAccuracyM &&
        compassOk(headingAccuracyDeg);
      return {
        kind: 'point',
        source: 'gps',
        bearingDeg,
        bearingKnown,
        distanceM: clamp ? rangeM : trueDistanceM,
        trueDistanceM,
        haloM,
        label,
        labelKind: kind,
        clamped: clamp,
        rangeM: Number.isFinite(rangeM) ? rangeM : null,
        rssiOverride: false,
        own: smOwn,
        peer: smPeer,
      };
    }
  }

  return { kind: 'list', source: 'rssi', distanceM: listDistance(rssiDistanceM), label: r6ListLabel(rssiDistanceM) };
}

function listDistance(rssiDistanceM) {
  return Number.isFinite(rssiDistanceM) ? Math.max(0, rssiDistanceM) : null;
}

/** "Nearby, no direction" row: unknown -> plain; < 5 m -> "Close by, no direction" (F3); else "(~N m)". */
export function r6ListLabel(rssiDistanceM) {
  const d = listDistance(rssiDistanceM);
  if (d == null) return 'Nearby, no direction';
  if (d < RADAR6.rssiNumberMinM) return 'Close by, no direction';
  return `Nearby, no direction (~${Math.round(d)} m)`;
}
