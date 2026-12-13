/**
 * PEER_VELOCITY wire codec (task 5cfdeabf, VELOCITY-BEARING). 12 bytes per sample, fixed layout, BE.
 *
 * This is the smallest thing the bearing estimator needs and nothing else: the sender's velocity in a
 * north-referenced frame, the instant it applies to, how accurate the sender believes it is, and a
 * sequence number so the receiver can tell a gap from a duplicate. It carries no position, no identity
 * beyond the frame it already rides in, and no bearing.
 *
 *   0    u8   header      version (high nibble) = 1, kind (low nibble) = 0x5
 *   1    u8   flags       bit0 velocity_valid, bit1 north_referenced, bit2 from_gnss_doppler
 *   2    u32  t_ms        sender monotonic milliseconds, big-endian, wraps at 2^32 (~49.7 days)
 *   6    i16  vx_mmps     east component,  mm/s, two's complement
 *   8    i16  vy_mmps     north component, mm/s, two's complement
 *  10    u8   sigma_mmps  sender's 1-sigma per-component speed error, 0 = unknown
 *  11    u8   seq         sample counter mod 256
 *
 * 12 bytes at 4 Hz is 48 B/s. `vx/vy` in mm/s covers ±32.767 m/s at 1 mm/s: a walking phone at
 * 1.3 m/s spends 1300 counts, so quantisation contributes 0.3 mm/s — two orders of magnitude below
 * the 80 mm/s that PDR velocity error actually costs, i.e. the field is not the precision limit.
 *
 * WHY `t_ms` AND NOTHING CLEVERER: the range rate is measured at the finder's range-sample times, so
 * the peer's velocity has to be interpolated to THOSE instants. A constant offset between the two
 * phone clocks shifts every interpolation by the same amount, and a shift of τ seconds changes Δv by
 * about a·τ (a = the walker's acceleration). That error is systematic, it does not look like noise in
 * the residuals, and it is the one failure mode this whole design is most sensitive to — see
 * tools/ranging/velocity_bearing_sim.mjs, table T4. A freshness/staleness gate cannot see it: the
 * offset moves the sample's apparent age in the same direction as it moves the interpolation, so the
 * packet looks fresh while being τ seconds wrong.
 */

export const PEER_VELOCITY_BYTES = 12;
export const PEER_VELOCITY_VERSION = 1;
export const PEER_VELOCITY_KIND = 0x5;
export const PEER_VELOCITY_FLAG_VALID = 1 << 0;
export const PEER_VELOCITY_FLAG_NORTH = 1 << 1;
export const PEER_VELOCITY_FLAG_GNSS_DOPPLER = 1 << 2;
export const PEER_VELOCITY_MAX_MMPS = 32767;

export const PEER_VELOCITY_CONSTANTS = Object.freeze({
  /** A velocity sample older than this is a refusal, not a number: at 1.4 m/s a walker moves 1.4 m in 1 s. */
  maxAgeMs: 500,
  /** Widest gap the interpolation may bridge. Above this the receiver reports no velocity at all. */
  maxGapMs: 1000,
  /** Clock offset between the two phones that the protocol must bound, enforced by the ranging round-trip. */
  maxClockOffsetMs: 50,
});

function u8(v) {
  return Number.isFinite(v) ? Math.max(0, Math.min(255, Math.round(v))) : 0;
}

function i16(v) {
  return Math.max(-32768, Math.min(32767, Math.round(v)));
}

/**
 * @param {{tMs:number, vxMmps:number, vyMmps:number, sigmaMmps?:number, seq?:number,
 *          valid?:boolean, northReferenced?:boolean, fromGnssDoppler?:boolean}} sample
 * @returns {Uint8Array} 12 bytes
 */
export function encodePeerVelocity(sample) {
  const out = new Uint8Array(PEER_VELOCITY_BYTES);
  out[0] = ((PEER_VELOCITY_VERSION & 0x0f) << 4) | (PEER_VELOCITY_KIND & 0x0f);
  let flags = 0;
  if (sample.valid !== false) flags |= PEER_VELOCITY_FLAG_VALID;
  if (sample.northReferenced !== false) flags |= PEER_VELOCITY_FLAG_NORTH;
  if (sample.fromGnssDoppler === true) flags |= PEER_VELOCITY_FLAG_GNSS_DOPPLER;
  out[1] = flags;
  const t = sample.tMs >>> 0;
  out[2] = (t >>> 24) & 0xff;
  out[3] = (t >>> 16) & 0xff;
  out[4] = (t >>> 8) & 0xff;
  out[5] = t & 0xff;
  const vx = i16(sample.vxMmps);
  const vy = i16(sample.vyMmps);
  out[6] = (vx >> 8) & 0xff;
  out[7] = vx & 0xff;
  out[8] = (vy >> 8) & 0xff;
  out[9] = vy & 0xff;
  out[10] = u8(sample.sigmaMmps ?? 0);
  out[11] = u8(sample.seq ?? 0);
  return out;
}

/**
 * @param {Uint8Array|number[]} bytes
 * @returns {{tMs:number, vx:number, vy:number, vxMmps:number, vyMmps:number, sigmaMmps:number,
 *            seq:number, valid:boolean, northReferenced:boolean, fromGnssDoppler:boolean}|null}
 *          null when the header, the version or the length is wrong — an unknown frame is dropped, never
 *          guessed at.
 */
export function decodePeerVelocity(bytes) {
  if (!bytes || bytes.length !== PEER_VELOCITY_BYTES) return null;
  const header = bytes[0] & 0xff;
  if ((header >> 4) !== PEER_VELOCITY_VERSION) return null;
  if ((header & 0x0f) !== PEER_VELOCITY_KIND) return null;
  const flags = bytes[1] & 0xff;
  const tMs = (((bytes[2] & 0xff) * 0x1000000) + ((bytes[3] & 0xff) << 16) + ((bytes[4] & 0xff) << 8) + (bytes[5] & 0xff)) >>> 0;
  const rawX = ((bytes[6] & 0xff) << 8) | (bytes[7] & 0xff);
  const rawY = ((bytes[8] & 0xff) << 8) | (bytes[9] & 0xff);
  const vxMmps = rawX & 0x8000 ? rawX - 0x10000 : rawX;
  const vyMmps = rawY & 0x8000 ? rawY - 0x10000 : rawY;
  return {
    tMs,
    vx: vxMmps / 1000,
    vy: vyMmps / 1000,
    vxMmps,
    vyMmps,
    sigmaMmps: bytes[10] & 0xff,
    seq: bytes[11] & 0xff,
    valid: (flags & PEER_VELOCITY_FLAG_VALID) !== 0,
    northReferenced: (flags & PEER_VELOCITY_FLAG_NORTH) !== 0,
    fromGnssDoppler: (flags & PEER_VELOCITY_FLAG_GNSS_DOPPLER) !== 0,
  };
}

/**
 * The receiver-side pairing rule, and the only correct way to use the packet: linear interpolation of
 * the peer's velocity to the instant of the finder's range sample, in the sender's timeline.
 *
 * Refuses (returns `{x, y, ...}` with `verdict: 'refuse'`) when the bracketing samples are stale or the
 * gap is too wide, when the sender flagged the sample invalid, or when the frame is not
 * north-referenced (a velocity in an unknown frame is worse than none).
 *
 * `samples` must be sorted by `tMs`; duplicates and out-of-order frames are the caller's problem
 * (the seq byte exists for that).
 *
 * @param {object[]} samples decoded PEER_VELOCITY frames
 * @param {number} tMs the instant to interpolate to, in the SENDER's timeline
 * @param {object} [opts] overrides for PEER_VELOCITY_CONSTANTS
 */
export function peerVelocityAt(samples, tMs, opts = {}) {
  const c = { ...PEER_VELOCITY_CONSTANTS, ...opts };
  const refuse = (reason) => ({ verdict: 'refuse', reason, x: null, y: null, sigmaMmps: null });
  if (!Array.isArray(samples) || samples.length === 0) return refuse('no_velocity_frames');
  for (const s of samples) {
    if (!s.valid || !s.northReferenced) return refuse(s.valid ? 'not_north_referenced' : 'sender_invalid');
  }
  const first = samples[0];
  const last = samples[samples.length - 1];
  if (tMs < first.tMs) {
    return first.tMs - tMs > c.maxAgeMs ? refuse('stale') : { verdict: 'ok', reason: 'clamped_first', x: first.vx, y: first.vy, sigmaMmps: first.sigmaMmps };
  }
  if (tMs > last.tMs) {
    return tMs - last.tMs > c.maxAgeMs ? refuse('stale') : { verdict: 'ok', reason: 'clamped_last', x: last.vx, y: last.vy, sigmaMmps: last.sigmaMmps };
  }
  for (let i = 1; i < samples.length; i += 1) {
    const a = samples[i - 1];
    const b = samples[i];
    if (tMs > b.tMs) continue;
    const gap = b.tMs - a.tMs;
    if (gap > c.maxGapMs) return refuse('gap_too_wide');
    if (gap <= 0) return { verdict: 'ok', reason: 'duplicate_instant', x: a.vx, y: a.vy, sigmaMmps: a.sigmaMmps };
    const f = (tMs - a.tMs) / gap;
    return {
      verdict: 'ok',
      reason: 'interpolated',
      x: a.vx + (b.vx - a.vx) * f,
      y: a.vy + (b.vy - a.vy) * f,
      sigmaMmps: Math.max(a.sigmaMmps, b.sigmaMmps),
    };
  }
  return refuse('stale');
}
