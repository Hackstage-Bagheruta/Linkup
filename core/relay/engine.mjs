/**
 * TE-0: a model of the CURRENT LinkUp relay engine (SPEC §6.1 receive pipeline, §6.2 outbound queue),
 * with policy hooks for TE-1. With `BASELINE_POLICY` it behaves exactly like the shipping code:
 *
 * | Rule | iOS | Android |
 * |---|---|---|
 * | Expiry: drop when now > created_at + ttl | RelayEngine.swift:245-248 | RelayEngine.kt:198-200 |
 * | Dedup check without insert, duplicate dropped silently | RelayEngine.swift:255-259 | RelayEngine.kt:206-209 |
 * | Dedup insert, expiry + 300 s clock skew, cap 4096 (earliest-expiring evicted) | RelayEngine.swift:283, :463-482 | RelayEngine.kt:228, :394-403 |
 * | A valid RECEIPT removes the acked MSG from the queue (anti-packet) | RelayEngine.swift:286-288 | RelayEngine.kt:233-235 |
 * | Deliver if dst == me or dst == broadcast; NEEDS_RECEIPT MSG → originate RECEIPT (hop 0, ttl 3600) | RelayEngine.swift:291-317 | RelayEngine.kt:238-275, :358-372 |
 * | Relay iff dst != me, hop < max_hops, src != me, me ∉ trace; append me to trace | RelayEngine.swift:322-333 | RelayEngine.kt:278-287 |
 * | Eligible for P: P ∉ sent_to, P != src, P ∉ trace, (hop == max && !BCAST) ⇒ P == dst; dst == P first | RelayEngine.swift:403-431 | RelayEngine.kt:300-311, :348-357 |
 * | sent_to += P only after the last chunk is acked | RelayEngine.swift:434-440 | RelayEngine.kt:322-325 |
 * | Queue: one entry per msg_id, cap 256, when full evict the soonest-expiring entry (own or relayed) | RelayEngine.swift:484-501 | RelayEngine.kt:380-391 |
 * | Expired queue entries pruned (now > expires_at) | RelayEngine.swift:570-572 | RelayEngine.kt:426 |
 *
 * Constants: BLEConstants.swift:36-41, :66-73; BleSpec.kt:20-21, :46-67.
 * Frames are plain objects; signature checks are assumed to pass (the simulator only generates valid BCAST).
 * No wire format is defined or changed here.
 */

export const RELAY_CONSTANTS = Object.freeze({
  maxHops: 2, // BLEConstants.defaultMaxHops / BleSpec.DEFAULT_MAX_HOPS
  queueCap: 256, // BLEConstants.queueCap / BleSpec.OUTBOUND_QUEUE_CAP
  dedupCap: 4096, // BLEConstants.dedupCap / BleSpec.SEEN_SET_CAP
  clockSkewSec: 300, // BLEConstants.clockSkewSec
  msgTtlSec: 3600, // defaultMsgTTLSec
  receiptTtlSec: 3600, // defaultReceiptTTLSec
  bcastTtlSec: 1800, // BleSpec.DEFAULT_BCAST_TTL_SEC
});

export const BROADCAST_ID = '*';
const NO_DROP = Object.freeze({ drop: [], refuse: false });

/** Policy hooks. Every hook of BASELINE_POLICY reproduces the shipping behaviour. */
export const BASELINE_POLICY = Object.freeze({
  name: 'baseline',
  /** Called when a duplicate msg_id arrives; may mutate the queued entry (e.g. dupCount). */
  onDuplicate(_entry) {},
  /** Final filter on an otherwise-eligible entry for peer P. ctx: { density, now }. */
  offer(_entry, _peerId, _ctx) {
    return true;
  },
  /** Index of the entry to evict when the queue is full. Shipping: soonest expiry, first minimum. */
  evictIndex(queue, _incoming) {
    let best = 0;
    for (let i = 1; i < queue.length; i++) if (queue[i].expiresAt < queue[best].expiresAt) best = i;
    return best;
  },
  /**
   * Called before a new entry is appended. Returns { drop: entries to remove first, refuse: true to not
   * enqueue the incoming frame }. Shipping: nothing (superseded stage updates stay queued, no per-source cap).
   */
  dropBeforeEnqueue(_queue, _frame, _own) {
    return NO_DROP;
  },
});

export function expiresAt(frame) {
  return frame.createdAt + frame.ttl;
}

export function relayedCopy(frame, relayId) {
  return { ...frame, hop: frame.hop + 1, trace: [...frame.trace, relayId] };
}

export class RelayNode {
  constructor(id, { policy = BASELINE_POLICY, constants = RELAY_CONSTANTS, newMsgId } = {}) {
    this.id = id;
    this.policy = policy;
    this.c = constants;
    this.newMsgId = newMsgId ?? (() => `${id}:r${++this._seq}`);
    this._seq = 0;
    /** msgId → dedup expiry (sec). */
    this.seen = new Map();
    /** Insertion-ordered queue of { frame, expiresAt, sentTo:Set, own, dupCount, nonDstSends, enqueuedAt }. */
    this.queue = [];
    /**
     * Bumped on every enqueue; keys the hasEligible cache. Only an enqueue (or a density change, also in the
     * key) can make a frame newly eligible: sends, duplicates (dupCount), RECEIPT purges, evictions and
     * expiry only ever remove eligibility.
     */
    this.version = 0;
    this._noneFor = new Map(); // peerId → `${version}:${density}` when nothing was eligible
    this.stats = { evictedOwn: 0, evictedRelayed: 0, policyDropped: 0, policyRefused: 0, receiptPurges: 0 };
  }

  isSeen(msgId) {
    return this.seen.has(msgId);
  }

  /** §6.1 receive pipeline. Returns { outcome, delivered, receipt }. */
  receive(frame, now) {
    if (frame.hop > frame.maxHops || frame.maxHops > this.c.maxHops) return { outcome: 'drop:maxHops' };
    if (now > expiresAt(frame)) return { outcome: 'drop:expired' };
    if (frame.createdAt > now + this.c.clockSkewSec) return { outcome: 'drop:clockSkew' };

    this._pruneSeen(now);
    if (this.seen.has(frame.msgId)) {
      const entry = this.queue.find((e) => e.frame.msgId === frame.msgId);
      if (entry) this.policy.onDuplicate(entry, frame, now);
      return { outcome: 'drop:duplicate' };
    }

    this._insertSeen(frame.msgId, expiresAt(frame) + this.c.clockSkewSec, now);

    if (frame.type === 'RECEIPT' && frame.ackOf) {
      const before = this.queue.length;
      this.queue = this.queue.filter((e) => e.frame.msgId !== frame.ackOf);
      if (this.queue.length !== before) this.stats.receiptPurges++;
    }

    const delivered = frame.dst === this.id || frame.dst === BROADCAST_ID;
    let receipt = null;
    if (delivered && frame.type === 'MSG' && frame.needsReceipt && frame.dst === this.id) {
      receipt = {
        msgId: this.newMsgId(),
        type: 'RECEIPT',
        hop: 0,
        maxHops: this.c.maxHops,
        src: this.id,
        dst: frame.src,
        trace: [],
        createdAt: now,
        ttl: this.c.receiptTtlSec,
        ackOf: frame.msgId,
        bytes: 32 + 8,
      };
      this.originate(receipt, now);
    }

    const canRelay =
      frame.dst !== this.id && frame.hop < frame.maxHops && frame.src !== this.id && !frame.trace.includes(this.id);
    if (canRelay) this._enqueue(relayedCopy(frame, this.id), now, false);

    if (delivered && canRelay) return { outcome: 'deliverAndRelay', delivered, receipt };
    if (delivered) return { outcome: 'deliver', delivered, receipt };
    if (canRelay) return { outcome: 'relay' };
    return { outcome: 'drop:cannotRelay' };
  }

  /** Locally originated frame: dedup insert + enqueue (RelayEngine.swift:388-392). */
  originate(frame, now) {
    this._insertSeen(frame.msgId, expiresAt(frame) + this.c.clockSkewSec, now);
    this._enqueue(frame, now, frame.src === this.id);
  }

  /** §6.2 eligibility for peer P, dst == P first, then insertion order. */
  eligible(peerId, now, ctx = {}) {
    this._pruneQueue(now);
    const direct = [];
    const relay = [];
    for (const entry of this.queue) {
      const f = entry.frame;
      if (entry.sentTo.has(peerId) || f.src === peerId || f.trace.includes(peerId)) continue;
      if (f.hop >= f.maxHops && f.type !== 'BCAST' && f.dst !== peerId) continue;
      if (!this.policy.offer(entry, peerId, { ...ctx, now, node: this })) continue;
      (f.dst === peerId ? direct : relay).push(entry);
    }
    return direct.concat(relay);
  }

  /**
   * Same predicate as eligible(), early exit. With `since`, only entries enqueued after `since` count
   * (the cooldown exception: "a new frame became eligible").
   */
  hasEligible(peerId, now, ctx = {}, since = -Infinity) {
    this._pruneQueue(now);
    // Pure speed-up: "nothing eligible for P" cannot change until the queue, policy state or density does.
    const key = `${this.version}:${ctx.density ?? 0}`;
    if (this._noneFor.get(peerId) === key) return false;
    let c = null;
    for (const entry of this.queue) {
      if (entry.enqueuedAt <= since) continue;
      const f = entry.frame;
      if (entry.sentTo.has(peerId) || f.src === peerId || f.trace.includes(peerId)) continue;
      if (f.hop >= f.maxHops && f.type !== 'BCAST' && f.dst !== peerId) continue;
      c ??= { ...ctx, now, node: this };
      if (!this.policy.offer(entry, peerId, c)) continue;
      return true;
    }
    if (since === -Infinity) this._noneFor.set(peerId, key);
    return false;
  }

  /** Called when the last chunk of `msgId` was acked by P. */
  markSent(msgId, peerId) {
    const entry = this.queue.find((e) => e.frame.msgId === msgId);
    if (!entry) return;
    entry.sentTo.add(peerId);
    if (entry.frame.dst !== peerId) entry.nonDstSends++;
  }

  _enqueue(frame, now, own) {
    this._pruneQueue(now);
    if (this.queue.some((e) => e.frame.msgId === frame.msgId)) return;
    const { drop, refuse } = this.policy.dropBeforeEnqueue(this.queue, frame, own);
    if (refuse) {
      this.stats.policyRefused++;
      return;
    }
    if (drop.length) {
      const ids = new Set(drop.map((e) => e.frame.msgId));
      this.queue = this.queue.filter((e) => !ids.has(e.frame.msgId));
      this.stats.policyDropped += ids.size;
    }
    const entry = { frame, expiresAt: expiresAt(frame), sentTo: new Set(), own, dupCount: 0, nonDstSends: 0, enqueuedAt: now };
    if (this.queue.length >= this.c.queueCap) {
      const idx = this.policy.evictIndex(this.queue, entry);
      if (idx < 0) return; // policy refuses the incoming frame instead
      const [victim] = this.queue.splice(idx, 1);
      if (victim.own) this.stats.evictedOwn++;
      else this.stats.evictedRelayed++;
    }
    this.queue.push(entry);
    this.version++;
  }

  _pruneQueue(now) {
    if (this.queue.some((e) => now > e.expiresAt)) this.queue = this.queue.filter((e) => now <= e.expiresAt);
  }

  _pruneSeen(now) {
    // Simulator speed-up: prune at most once per simulated second. An entry can outlive its expiry by < 1 s,
    // which no metric can observe (dedup expiry is ttl + 300 s, longer than any simulated run).
    const sec = Math.floor(now);
    if (sec === this._prunedSec) return;
    this._prunedSec = sec;
    for (const [id, exp] of this.seen) if (now > exp) this.seen.delete(id);
  }

  _insertSeen(msgId, exp, now) {
    if (!this.seen.has(msgId) && this.seen.size >= this.c.dedupCap) {
      this._pruneSeen(now);
      if (this.seen.size >= this.c.dedupCap) {
        let victim = null;
        let min = Infinity;
        for (const [id, e] of this.seen) if (e < min) [min, victim] = [e, id];
        this.seen.delete(victim);
      }
    }
    this.seen.set(msgId, exp);
  }
}
