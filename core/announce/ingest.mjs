/**
 * ANNOUNCE-PEER-RELAY: one ingest for the two ways an organizer announcement reaches a phone.
 *
 * An announcement is always ONE object on the wire — a signed BCAST frame (type 0x03, payload[0] = key_id,
 * payload[1] = kind, SPEC §5.3/§7.1). It reaches a phone through exactly two transport paths:
 *
 *   1. HTTP   `GET /device/v1/announcements` → row.frame_hex  (desk → phone, straight from the organizer)
 *   2. BLE    a reassembled BCAST frame handed over by a *peer* (relayed 0, 1 or `max_hops` times)
 *
 * The only difference between the two paths allowed to matter is the delivery bookkeeping: a locally fetched
 * copy is not a hop, so it must not spend hop budget and must not touch the hop trace. Everything else — is
 * this frame really signed by organizer key `key_id`, is it expired, is it a `msg_id` we already show — is
 * decided in exactly one place, by the same decoder, from the same bytes.
 *
 * THE INVARIANT THIS MODULE EXISTS TO KEEP:
 *
 *   **A peer is a courier, never an authority.** `peerId` is recorded for diagnostics and is never consulted
 *   when choosing a verification key — there is no map from "who handed it to me" to "which key to trust".
 *   A peer that forwards a frame it cannot itself verify therefore gets nothing displayed: the frame either
 *   verifies against the organizer key table or it is dropped (or held as `pending` for an unknown key_id,
 *   which is a *wait*, not a display entry). This is the same rule the desk applies to its own HTTP copy.
 *
 * Signature verification, header rules (§5.1: length, `dst_id == BROADCAST_ID`, reserved `src_id`) and the
 * §7.1 order (`key_id` in the table → `src_id == SHA-256(pk)[0..8]` → Ed25519) are NOT restated here: they
 * live in `core/reports/report.mjs#decodeFrame`, which decodes ALERT/STAGE_UPDATE next to the LOW-6 kinds.
 * This module adds only the receive-pipeline concerns: expiry, clock skew, dedup, hop budget, pending keys.
 *
 * No wire format is defined or changed here (no new opcode, no second codec).
 */

import { ANNOUNCE_CONSTANTS, REPORT_CONSTANTS, decodeFrame } from '../reports/report.mjs';

/** Where a frame came from. Only `ble` may spend hop budget; see `relayCopy`. */
export const INGEST_PATH = Object.freeze({
  /** A signed BCAST frame from the radio, possibly relayed by a peer. */
  BLE: 'ble',
  /** The same frame fetched from the desk's `/device/v1/announcements` feed (`frame_hex`). */
  HTTP: 'http',
});

export const INGEST_OUTCOME = Object.freeze({
  /** Verified against the organizer key table and now on screen (once per `msg_id`). */
  DELIVER: 'deliver',
  /** Refused. `reason` names why; nothing is displayed and nothing is remembered. */
  DROP: 'drop',
  /**
   * The frame's `key_id` is not in the key table yet, so it cannot be judged. It is HELD — never displayed
   * optimistically — and re-verified by `addOrgKey`, which either delivers it or refuses it then.
   */
  PENDING: 'pending',
  /** A `msg_id` this phone already shows. The second copy (on either path) changes nothing. */
  DUPLICATE: 'duplicate',
});

/** SPEC §6.1 step 2 / §5.2: shared clock-skew tolerance, and the hop budget of every relayable frame. */
export const INGEST_LIMITS = Object.freeze({
  clockSkewSec: 300,
  /** SPEC §5.2 `max_hops` ceiling (`BleSpec.MAX_HOPS_LIMIT` / `BLEConstants.maxHops`). */
  maxHopsLimit: 2,
  /** Dedup lifetime after expiry (§6.1 step 5: `expires_at + 300 s`), as in RelayEngine. */
  dedupGraceSec: 300,
});

/**
 * Refusal reasons that are NOT frame-decode reasons. They are local log vocabulary (never on the air) and are
 * spelled to match the phone ports where one exists (`duplicate`, `expired`, `max_hops`).
 */
export const INGEST_REFUSAL = Object.freeze({
  /** The caller handed over something that is not even hex. */
  FRAME_HEX: 'frame_hex',
  /** `now > created_at + ttl_sec` (§6.1 step 2). */
  EXPIRED: 'expired',
  /** `created_at` is more than 300 s in the future (§6.1 step 2). */
  CLOCK_SKEW: 'clock_skew',
  /** `hop_count > max_hops`, or `max_hops` above the SPEC ceiling: the frame has no journey left. */
  MAX_HOPS: 'max_hops',
  /** Replay: this `msg_id` is already shown (or was already refused as a duplicate). */
  DUPLICATE: 'duplicate',
  /**
   * An HTTP row's own copy of the announcement (msg_id/created_at/ttl/key_id/kind) disagrees with the signed
   * frame it ships. The row is lying about bytes it does not sign, so the row is refused rather than believed.
   * A row's *text* is never compared this way: the text on screen always comes from the frame.
   */
  ROW_MISMATCH: 'row_mismatch',
});

const LOCAL_REFUSALS = new Set(Object.values(INGEST_REFUSAL));

/** Default clock: unix seconds, so a caller can inject a fake one. */
const wallClockSec = () => Math.floor(Date.now() / 1000);

/** `Uint8Array`/`Buffer`/hex → lowercase hex, or null when the input is not usable hex. */
function toHex(raw) {
  if (typeof raw === 'string') {
    const s = raw.trim().toLowerCase();
    if (s.length === 0 || s.length % 2 !== 0 || !/^[0-9a-f]+$/.test(s)) return null;
    return s;
  }
  if (raw instanceof Uint8Array) {
    if (raw.length === 0) return null;
    return Buffer.from(raw).toString('hex');
  }
  return null;
}

/**
 * Appends this phone to the hop trace of `rawHex` WITHOUT touching the bytes the signature covers.
 *
 * `signedBytes` (§7.1) is the 38-byte header with `hop_count` forced to 0, then the payload: neither the hop
 * trace nor `hop_count` is signed, which is exactly why a relay can forward a frame it cannot re-sign. This
 * splice changes only byte 3 (`hop_count`) and inserts `relayId` after the existing trace, so `payload` and
 * `signature` stay byte-identical and the frame still verifies at every later hop.
 *
 * Nothing else about the frame moves: `created_at` and `ttl_sec` are copied verbatim, so a relay can neither
 * extend an announcement's life nor shorten it (§6.1 step 7 "without modifying … payload").
 *
 * @returns {string|null} the relayed frame, or null when this phone is already in the trace.
 */
export function relayCopy(rawHex, relayIdHex) {
  const f = Buffer.from(rawHex, 'hex');
  if (f.length < 38) return null;
  const hopCount = f[3];
  const traceEnd = 38 + 8 * hopCount;
  const payloadLen = f.readUInt16BE(36);
  if (f.length !== traceEnd + payloadLen + REPORT_CONSTANTS.signatureLen) return null;
  const trace = f.subarray(38, traceEnd);
  const me = Buffer.from(relayIdHex, 'hex');
  for (let i = 0; i < trace.length; i += 8) {
    if (trace.subarray(i, i + 8).equals(me)) return null; // already relayed by me: no loop
  }
  const out = Buffer.concat([
    f.subarray(0, 3), // version, type, flags
    Buffer.from([hopCount + 1, f[4]]), // hop_count + 1, max_hops carried over
    f.subarray(5, 38), // reserved, msg_id, created_at, ttl_sec, src_id, dst_id, payload_len
    trace, // existing hops, untouched
    me, // this phone
    f.subarray(traceEnd, traceEnd + payloadLen), // payload: byte-identical
    f.subarray(traceEnd + payloadLen), // Ed25519 signature: byte-identical
  ]);
  return out.toString('hex');
}

/**
 * The one ingest both arrival paths use.
 *
 * ```js
 * const ingest = new AnnouncementIngest({ orgKeys: { 1: deskPkHex }, ownId: myUserIdHex });
 * const ble  = ingest.ingest(peerFrameBytes, { path: INGEST_PATH.BLE,  peerId: peer });
 * const http = ingest.ingest(row.frame_hex,   { path: INGEST_PATH.HTTP, row });
 * ```
 */
export class AnnouncementIngest {
  /** key_id (number) → Ed25519 public key hex. The ONLY trust input of this class. */
  #orgKeys = new Map();
  /** msg_id (hex) → dedup expiry (unix sec). One dedup set for both paths. */
  #seen = new Map();
  /** raw frame hex → how it arrived. Frames whose key_id is unknown: held, never displayed. */
  #pending = new Map();
  /** msg_id (hex) → the announcement on screen, insertion-ordered for the display list. */
  #delivered = new Map();

  /**
   * @param {object} [options]
   * @param {Record<string|number, string>} [options.orgKeys] key_id → public key hex (§7.2 key table).
   * @param {string|null} [options.ownId] this phone's `user_id` hex, used ONLY to write the hop trace.
   * @param {() => number} [options.now] clock, unix seconds.
   * @param {number} [options.maxSeen] dedup cap (§6.1 step 5: 4096).
   * @param {number} [options.maxPending] how many unknown-key frames may be held before the oldest is dropped.
   * @param {number} [options.maxDelivered] display-list cap.
   */
  constructor({ orgKeys = {}, ownId = null, now = wallClockSec, maxSeen = 4096, maxPending = 64, maxDelivered = 200 } = {}) {
    this.ownId = ownId;
    this.maxSeen = maxSeen;
    this.maxPending = maxPending;
    this.maxDelivered = maxDelivered;
    this.clock = now;
    for (const [keyId, pkHex] of Object.entries(orgKeys)) this.#setKey(Number(keyId), pkHex);
  }

  // MARK: - Key table (§7.2)

  /**
   * Adds one organizer key and re-verifies everything held for an unknown `key_id`.
   *
   * This is the whole answer to "an announcement that arrives before the keys are fetched": the frame was
   * never shown while its `key_id` was unknown, and it is verified — with the ordinary decoder — the moment
   * the key exists. A frame that is *badly* signed is refused here, so a peer cannot win by making the phone
   * wait: the wait ends in verification, not in trust.
   *
   * ANNOUNCE-OFFLINE-RELAY: the re-verified frame is also handed back as a relay copy (`relayed`), because a
   * phone that was holding it was, until this moment, not transmitting it — and it may be the only phone in
   * radio range of the ones that still need it. `docs/ops/ANNOUNCE-OFFLINE-RELAY.md` §4 is the operator view;
   * both phone engines do the same thing one level down (`RelayEngine.kt` `reverifyPendingLocked` calls
   * `onReceiveRaw`, which enqueues; `AppState.reverifyHeldOrganizerFrames` calls `handleIncomingRawFrame`,
   * which does too). Leaving it out is what turned "held, then verified" into "held, then verified, then
   * silently stops travelling".
   *
   * @returns {{added: boolean, reverified: object[], relayed: string[], refused: {rawHex: string, reason: string}[],
   *            pending: number}}
   */
  addOrgKey(keyId, pkHex) {
    const added = this.#setKey(keyId, pkHex);
    const reverified = [];
    const relayed = [];
    const refused = [];
    if (added) {
      for (const [rawHex, ctx] of [...this.#pending]) {
        const result = this.#pipeline(rawHex, ctx);
        if (result.outcome === INGEST_OUTCOME.PENDING) continue;
        this.#pending.delete(rawHex);
        if (result.outcome === INGEST_OUTCOME.DELIVER) {
          reverified.push(result.announcement);
          // The copy to put on the air now that the frame is verified (`null` when the budget is spent or this
          // phone is not identified, which are the same rules as an ordinary relay).
          if (result.relayedFrameHex) relayed.push(result.relayedFrameHex);
        } else {
          refused.push({ rawHex, reason: result.reason });
        }
      }
    }
    return { added, reverified, relayed, refused, pending: this.#pending.size };
  }

  /** Adds/replaces a batch of keys; the return value is `addOrgKey`'s, accumulated. */
  addOrgKeys(orgKeys) {
    const out = { added: false, reverified: [], relayed: [], refused: [], pending: this.#pending.size };
    for (const [keyId, pkHex] of Object.entries(orgKeys)) {
      const one = this.addOrgKey(Number(keyId), pkHex);
      out.added = out.added || one.added;
      out.reverified.push(...one.reverified);
      out.relayed.push(...one.relayed);
      out.refused.push(...one.refused);
      out.pending = one.pending;
    }
    return out;
  }

  /** `key_id` values this phone can verify right now (public keys only, never a seed). */
  orgKeyIds() {
    return [...this.#orgKeys.keys()].sort((a, b) => a - b);
  }

  // MARK: - The receive pipeline

  /**
   * Ingests one frame from either path.
   *
   * @param {string|Uint8Array} raw the frame exactly as it arrived (`frame_hex`, or BLE reassembled bytes).
   * @param {object} options
   * @param {'ble'|'http'} options.path which path delivered it — bookkeeping only, never a trust decision.
   * @param {string|null} [options.peerId] who handed it over (BLE). Diagnostics only.
   * @param {object|null} [options.row] the desk's JSON row when `path === 'http'`, checked against the frame.
   * @returns {{outcome: string, reason?: string, announcement?: object, relayedFrameHex?: string|null,
   *            pending?: number, path: string}}
   */
  ingest(raw, { path, peerId = null, row = null } = {}) {
    if (path !== INGEST_PATH.BLE && path !== INGEST_PATH.HTTP) {
      throw new RangeError(`ingest needs a path from INGEST_PATH, got ${String(path)}`);
    }
    const rawHex = toHex(raw);
    if (rawHex === null) {
      return { outcome: INGEST_OUTCOME.DROP, reason: INGEST_REFUSAL.FRAME_HEX, path };
    }
    const ctx = { path, peerId, row };
    const result = this.#pipeline(rawHex, ctx);
    if (result.outcome === INGEST_OUTCOME.PENDING) {
      this.#holdForKeys(rawHex, ctx);
      return { outcome: INGEST_OUTCOME.PENDING, reason: 'unknown_key', pending: this.#pending.size, path };
    }
    return { ...result, path };
  }

  /** Verified announcements, newest `created_at` first (the display list). */
  announcements() {
    return [...this.#delivered.values()]
      .slice()
      .sort((a, b) => (b.createdAt - a.createdAt) || (a.msgId < b.msgId ? -1 : 1));
  }

  /** How many frames are held for a `key_id` this phone does not have yet. */
  pendingCount() {
    return this.#pending.size;
  }

  /** The held frames, oldest first — for diagnostics and tests. */
  pendingFrames() {
    return [...this.#pending.keys()];
  }

  /** True when `msg_id` is already accounted for (shown, or refused as a duplicate). */
  isSeen(msgIdHex) {
    return this.#seen.has(String(msgIdHex).toLowerCase());
  }

  seenCount() {
    return this.#seen.size;
  }

  // MARK: - Internals

  /**
   * Decode → hop budget → expiry/skew → dedup → row agreement → deliver.
   *
   * Exactly one decode call, and it is the shared one: `peerId` cannot reach it, so "the peer said so" is not
   * an input to verification anywhere in this class.
   */
  #pipeline(rawHex, ctx) {
    const decoded = decodeFrame(rawHex, Object.fromEntries(this.#orgKeys));
    if (!decoded.ok) {
      if (decoded.reason === 'unknown_key') return { outcome: INGEST_OUTCOME.PENDING };
      return { outcome: INGEST_OUTCOME.DROP, reason: decoded.reason };
    }
    // This ingest is the announcement path only: the shared decoder also accepts the LOW-6 REPORT/VOTE/RESOLVE
    // kinds, and those belong to `ReportProtocol`/`IssueReportCodec`, not to the announcements list.
    if (decoded.kind !== 'alert' && decoded.kind !== 'stage') {
      return { outcome: INGEST_OUTCOME.DROP, reason: 'unknown_kind' };
    }

    if (decoded.maxHops > INGEST_LIMITS.maxHopsLimit || decoded.hopCount > decoded.maxHops) {
      return { outcome: INGEST_OUTCOME.DROP, reason: INGEST_REFUSAL.MAX_HOPS };
    }

    const now = this.clock();
    const expiresAt = decoded.createdAt + decoded.ttlSec;
    if (now > expiresAt) return { outcome: INGEST_OUTCOME.DROP, reason: INGEST_REFUSAL.EXPIRED };
    if (decoded.createdAt > now + INGEST_LIMITS.clockSkewSec) {
      return { outcome: INGEST_OUTCOME.DROP, reason: INGEST_REFUSAL.CLOCK_SKEW };
    }

    this.#pruneSeen(now);
    if (this.#seen.has(decoded.msgId)) {
      return { outcome: INGEST_OUTCOME.DUPLICATE, reason: INGEST_REFUSAL.DUPLICATE };
    }

    // The desk's row repeats what it signed. A row that disagrees with its own frame is refused; it is never
    // allowed to correct the frame, and its text is never the text on screen.
    const mismatch = ctx.row ? rowMismatch(ctx.row, decoded) : null;
    if (mismatch) {
      return { outcome: INGEST_OUTCOME.DROP, reason: INGEST_REFUSAL.ROW_MISMATCH, detail: mismatch };
    }

    this.#insertSeen(decoded.msgId, expiresAt + INGEST_LIMITS.dedupGraceSec);
    const announcement = Object.freeze({
      msgId: decoded.msgId,
      keyId: decoded.keyId,
      kind: decoded.kind,
      text: decoded.text,
      createdAt: decoded.createdAt,
      ttlSec: decoded.ttlSec,
      expiresAt,
      srcId: decoded.srcId,
      hopCount: decoded.hopCount,
      maxHops: decoded.maxHops,
      frameHex: rawHex,
      path: ctx.path,
      /** Diagnostics. Deliberately excluded from every verification decision above. */
      peerId: ctx.peerId ?? null,
    });
    this.#delivered.set(announcement.msgId, announcement);
    this.#evictDelivered();
    this.#pending.delete(rawHex); // a copy of this msg_id is now on screen; the held copy is moot

    // §6.1 step 7: a verified announcement is forwarded onward, WHICHEVER path delivered it.
    //
    // ANNOUNCE-OFFLINE-RELAY: this is the link the whole offline relay hangs on. A festival has one phone with a
    // usable connection at a time; the phones around it have none, and they can only hear the desk's signature
    // because this phone rebroadcasts the bytes it fetched. Skipping the queue for `path === 'http'` — which this
    // module did until 7ae700aa — means the ONE phone that can reach the desk never hands the frame to the radio,
    // so every offline phone in range gets nothing. Both phone engines already rebroadcast a fetched frame
    // (`RelayEngine.kt` step 7 via `canRelay`, `RelayEngine.swift` step 7 via `canRelay`); this keeps the
    // reference honest with them.
    //
    // What a fetch must NOT do, and still does not: spend hop budget. "An HTTP fetch is not a hop" means the
    // received `hop_count` is left exactly as the desk signed it (0) and is not reset or renumbered — the budget
    // is spent by the transmission below, once, like any other relay. `relayedFrameHex` is the copy this phone
    // puts on the air, so for a desk row it is hop 1 with this phone in the trace, byte-identical payload and
    // signature.
    let relayedFrameHex = null;
    if (this.ownId && decoded.hopCount < decoded.maxHops) {
      relayedFrameHex = relayCopy(rawHex, this.ownId);
    }

    return { outcome: INGEST_OUTCOME.DELIVER, announcement, relayedFrameHex };
  }

  #holdForKeys(rawHex, ctx) {
    if (this.#pending.has(rawHex)) return;
    if (this.#pending.size >= this.maxPending) {
      // Bounded: the oldest held frame goes first. Nothing is displayed either way.
      const oldest = this.#pending.keys().next().value;
      this.#pending.delete(oldest);
    }
    this.#pending.set(rawHex, ctx);
  }

  #setKey(keyId, pkHex) {
    if (!Number.isInteger(keyId) || keyId < 1 || keyId > ANNOUNCE_CONSTANTS.maxOrgKeyId) {
      throw new RangeError(`key_id must be 1..${ANNOUNCE_CONSTANTS.maxOrgKeyId} (§7.2), got ${keyId}`);
    }
    const hex = toHex(pkHex);
    if (hex === null || hex.length !== 64) {
      throw new RangeError(`organizer public key must be 32 bytes of hex, got ${String(pkHex)}`);
    }
    const previous = this.#orgKeys.get(keyId);
    this.#orgKeys.set(keyId, hex);
    return previous !== hex;
  }

  #insertSeen(msgId, expirySec) {
    if (!this.#seen.has(msgId) && this.#seen.size >= this.maxSeen) {
      let victim = null;
      let soonest = Infinity;
      for (const [id, exp] of this.#seen) {
        if (exp < soonest) [soonest, victim] = [exp, id];
      }
      if (victim !== null) this.#seen.delete(victim);
    }
    this.#seen.set(msgId, expirySec);
  }

  #pruneSeen(now) {
    if (this.#seen.size === 0) return;
    for (const [id, exp] of this.#seen) if (now > exp) this.#seen.delete(id);
  }

  #evictDelivered() {
    while (this.#delivered.size > this.maxDelivered) {
      const oldest = this.#delivered.keys().next().value;
      this.#delivered.delete(oldest);
    }
  }
}

/**
 * Compares a desk row's own copy of an announcement with the frame it ships.
 *
 * Only the fields the frame actually signs are compared: a disagreement means the row is describing different
 * bytes than the ones this phone will show, which is the shape of a tampering proxy between desk and phone.
 * `title`/`body` are NOT compared — the live desk derives them from the frame's text, and even a hostile
 * value there cannot change what is displayed, because the displayed text always comes from the frame.
 *
 * @returns {string[]|null} the disagreeing fields, or null when the row agrees (or says nothing).
 */
export function rowMismatch(row, decoded) {
  if (!row || typeof row !== 'object') return null;
  const wrong = [];
  const same = (declared, actual) => declared === undefined || declared === null || String(declared).toLowerCase() === actual;
  if (!same(row.msg_id ?? row.msgId, decoded.msgId)) wrong.push('msg_id');
  if (!same(row.created_at ?? row.createdAt, String(decoded.createdAt))) wrong.push('created_at');
  if (!same(row.ttl_sec ?? row.ttlSec, String(decoded.ttlSec))) wrong.push('ttl_sec');
  if (!same(row.key_id ?? row.keyId, String(decoded.keyId))) wrong.push('key_id');
  const declaredKind = row.kind;
  if (declaredKind !== undefined && declaredKind !== null) {
    const mirror = String(declaredKind).toLowerCase();
    const expected = decoded.kind === 'stage' ? ['stage', 'stage_update', 'stageupdate'] : ['alert'];
    if (!expected.includes(mirror)) wrong.push('kind');
  }
  return wrong.length === 0 ? null : wrong;
}

/** True when `reason` is one this module refused with, rather than a frame-decode reason. */
export function isLocalRefusal(reason) {
  return LOCAL_REFUSALS.has(reason);
}
