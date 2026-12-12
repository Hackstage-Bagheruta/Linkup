#!/usr/bin/env node
/**
 * TE-0: discrete-event simulator for LinkUp's BLE relay layer.
 *
 * Models the CURRENT protocol (2-hop store-and-forward flooding, <=4 outbound GATT slots,
 * queue cap 256, identity-read connections, RECEIPT anti-packet) and the TE-1 policy hooks
 * (duplicate suppression, density-shrinking copy budget, queue quotas, superseded-BCAST purge,
 * target ranking + exploration, identity-read throttle).
 *
 * No app code, no wire change. Deterministic: every run is a pure function of its config, and
 * `seed` drives movement, RSSI noise and traffic. See docs/research/relay-sim-results.md.
 *
 * Run:
 *   node core/relay/sim.mjs                 # baseline vs optimized, density 10/50/200
 *   node core/relay/sim.mjs --density 50 --policy optimized --seed 7 --json
 *   node --test core/relay/sim.test.mjs
 */

import { pathToFileURL } from 'node:url';

export const DENSITIES = Object.freeze([10, 50, 200]);
export const POLICIES = Object.freeze(['baseline', 'optimized']);

export const DEFAULT_CONFIG = Object.freeze({
  seed: 7,
  density: 50,
  nodes: null, // derived from density when null
  rangeM: 20,
  speedMps: 0.7,
  horizonSec: 180,
  tickSec: 1,
  slots: 4,
  queueCap: 256,
  dedupCap: 4096,
  messagesPerNode: 2,
  broadcasts: 2,
  broadcastIntervalSec: 60,
  msgTtlSec: 3600,
  bcastTtlSec: 1800,
  receiptTtlSec: 3600,
  maxHops: 2,
  connectSec: 0.25,
  frameSec: 0.02,
  maxFramesPerConnection: 24,
  identitySec: 0.4,
  identityRefreshSec: 900,
  policy: 'baseline',
  params: Object.freeze({
    dupSuppressC: 2,
    bcastDupSuppressC: 3,
    copyBudgetLow: 4,
    copyBudgetMid: 2,
    copyBudgetHigh: 1,
    lowDensityMax: 30,
    midDensityMax: 100,
    queueOwnShare: 0.5,
    queueDirectShare: 0.3,
    supersedeBcast: true,
    targetRanking: true,
    explorationEvery: 4,
    identityPer10sLow: 8,
    identityPer10sHigh: 1,
  }),
});

const BROADCAST_ID = 'all';

// ---------------------------------------------------------------------------------------------
// Deterministic PRNG (mulberry32)
// ---------------------------------------------------------------------------------------------

export function makeRng(seed) {
  let a = seed >>> 0;
  return function rng() {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function pick(rng, list) {
  return list[Math.floor(rng() * list.length)];
}

// ---------------------------------------------------------------------------------------------
// Queues / dedup (exported for unit tests)
// ---------------------------------------------------------------------------------------------

function classOf(frame, nodeId) {
  if (frame.origin === nodeId) return 'own';
  if (frame.dst !== BROADCAST_ID && frame.hop >= 1) return 'direct';
  return 'relay';
}

const CLASS_RANK = { relay: 1, direct: 2, own: 3 };

/** Bounded outbound queue. Baseline evicts earliest expiry; optimized preserves own/direct classes. */
export class OutboundQueue {
  constructor(cap = 256, opts = {}) {
    this.cap = cap;
    this.nodeId = opts.nodeId ?? null;
    this.policy = opts.policy ?? 'baseline';
    this.params = opts.params ?? DEFAULT_CONFIG.params;
    this.entries = [];
  }

  get length() {
    return this.entries.length;
  }

  classOf(frame) {
    return classOf(frame, this.nodeId);
  }

  /** Returns true when inserted, false when the new frame was dropped. */
  enqueue(frame) {
    if (this.entries.length < this.cap) {
      this.entries.push(frame);
      return true;
    }
    if (this.policy !== 'optimized') {
      const soonest = this.entries.reduce((a, b) => (a.expiresAt <= b.expiresAt ? a : b));
      this.remove(soonest.id);
      this.entries.push(frame);
      return true;
    }
    const newRank = CLASS_RANK[this.classOf(frame)];
    let victim = null;
    let victimRank = Infinity;
    for (const entry of this.entries) {
      const rank = CLASS_RANK[this.classOf(entry)];
      if (rank < victimRank || (rank === victimRank && (!victim || entry.expiresAt < victim.expiresAt))) {
        victim = entry;
        victimRank = rank;
      }
    }
    if (!victim || victimRank >= newRank) return false;
    this.remove(victim.id);
    this.entries.push(frame);
    return true;
  }

  remove(id) {
    const i = this.entries.findIndex((f) => f.id === id);
    if (i >= 0) this.entries.splice(i, 1);
    return i >= 0;
  }

  expire(now) {
    this.entries = this.entries.filter((f) => f.expiresAt > now);
  }

  /** TE-1: drop older queued stage updates for the same stage. Returns removed count. */
  supersedeBcast(stage, createdAt) {
    if (!stage) return 0;
    const before = this.entries.length;
    this.entries = this.entries.filter(
      (f) => !(f.type === 'BCAST' && f.stage === stage && f.createdAt < createdAt),
    );
    return before - this.entries.length;
  }

  eligibleTo(peerId, maxHops) {
    return this.entries.filter((f) => eligibleFrame(f, peerId, maxHops));
  }
}

/** Bounded seen-set (msg_id -> expiry), earliest-expiry eviction, like SPEC §6.1. */
export class DedupSet {
  constructor(cap = 4096) {
    this.cap = cap;
    this.map = new Map();
  }

  get size() {
    return this.map.size;
  }

  has(id, now) {
    const expiry = this.map.get(id);
    if (expiry === undefined) return false;
    if (expiry < now) {
      this.map.delete(id);
      return false;
    }
    return true;
  }

  add(id, expiry) {
    if (!this.map.has(id) && this.map.size >= this.cap) {
      let oldestId = null;
      let oldest = Infinity;
      for (const [key, value] of this.map) {
        if (value < oldest) {
          oldest = value;
          oldestId = key;
        }
      }
      if (oldestId !== null) this.map.delete(oldestId);
    }
    this.map.set(id, expiry);
  }
}

// ---------------------------------------------------------------------------------------------
// Frames / eligibility / policy
// ---------------------------------------------------------------------------------------------

function makeFrame(type, src, dst, now, cfg, extra = {}) {
  const ttl = type === 'BCAST' ? cfg.bcastTtlSec : type === 'RECEIPT' ? cfg.receiptTtlSec : cfg.msgTtlSec;
  return {
    id: extra.id ?? `${type}-${src}-${now}-${extra.seq ?? 0}`,
    type,
    src,
    dst,
    origin: extra.origin ?? src,
    hop: extra.hop ?? 0,
    maxHops: extra.maxHops ?? cfg.maxHops,
    createdAt: extra.createdAt ?? now,
    expiresAt: (extra.createdAt ?? now) + ttl,
    trace: extra.trace ? [...extra.trace] : [],
    sentTo: new Set(extra.sentTo ?? []),
    dups: extra.dups ?? 0,
    relayBudget: extra.relayBudget ?? 0,
    stage: extra.stage ?? null,
    receiptFor: extra.receiptFor ?? null,
  };
}

function cloneForRelay(frame, nodeId, cfg, policy) {
  const half = Math.max(1, Math.floor(frame.relayBudget / 2));
  const budget =
    policy === 'optimized' && (frame.type === 'MSG' || frame.type === 'RECEIPT') && frame.dst !== BROADCAST_ID
      ? Math.max(1, half)
      : 0;
  return makeFrame(frame.type, frame.src, frame.dst, frame.createdAt, cfg, {
    id: frame.id,
    origin: frame.origin,
    hop: frame.hop + 1,
    maxHops: frame.maxHops,
    createdAt: frame.createdAt,
    expiresAt: frame.expiresAt,
    trace: [...frame.trace, nodeId],
    dups: frame.dups,
    relayBudget: budget,
    stage: frame.stage,
    receiptFor: frame.receiptFor,
  });
}

export function eligibleFrame(frame, peerId, maxHops) {
  if (peerId === frame.src || frame.trace.includes(peerId) || frame.sentTo.has(peerId)) return false;
  if (frame.hop >= Math.min(frame.maxHops, maxHops) && frame.type !== 'BCAST' && peerId !== frame.dst) {
    return false;
  }
  return true;
}

function policyAllows(frame, peerId, cfg) {
  if (cfg.policy !== 'optimized') return true;
  const p = cfg.params;
  if ((frame.type === 'MSG' || frame.type === 'RECEIPT') && peerId !== frame.dst) {
    if (frame.dups >= p.dupSuppressC) return false;
    if (frame.relayBudget <= 0) return false;
  }
  if (frame.type === 'BCAST' && frame.dups >= p.bcastDupSuppressC) return false;
  return true;
}

function copyBudgetForDensity(density, params) {
  if (density <= params.lowDensityMax) return params.copyBudgetLow;
  if (density <= params.midDensityMax) return params.copyBudgetMid;
  return params.copyBudgetHigh;
}

// ---------------------------------------------------------------------------------------------
// Small binary heap for the event queue
// ---------------------------------------------------------------------------------------------

class MinHeap {
  constructor() {
    this.items = [];
  }

  get size() {
    return this.items.length;
  }

  push(item) {
    const a = this.items;
    a.push(item);
    let i = a.length - 1;
    while (i > 0) {
      const parent = (i - 1) >> 1;
      if (a[parent].t <= a[i].t) break;
      [a[parent], a[i]] = [a[i], a[parent]];
      i = parent;
    }
  }

  pop() {
    const a = this.items;
    if (a.length === 0) return undefined;
    const top = a[0];
    const last = a.pop();
    if (a.length && last) {
      a[0] = last;
      let i = 0;
      for (;;) {
        const l = 2 * i + 1;
        const r = l + 1;
        let best = i;
        if (l < a.length && a[l].t < a[best].t) best = l;
        if (r < a.length && a[r].t < a[best].t) best = r;
        if (best === i) break;
        [a[best], a[i]] = [a[i], a[best]];
        i = best;
      }
    }
    return top;
  }
}

// ---------------------------------------------------------------------------------------------
// Simulation
// ---------------------------------------------------------------------------------------------

function distance(a, b) {
  return Math.hypot(a.x - b.x, a.y - b.y);
}

function randomPoint(rng, side) {
  return { x: rng() * side, y: rng() * side };
}

function moveNode(node, rng, cfg, side) {
  if (!node.target) node.target = randomPoint(rng, side);
  const dx = node.target.x - node.x;
  const dy = node.target.y - node.y;
  const d = Math.hypot(dx, dy);
  const step = cfg.speedMps * cfg.tickSec;
  if (d <= step) {
    node.x = node.target.x;
    node.y = node.target.y;
    node.target = randomPoint(rng, side);
  } else {
    node.x += (dx / d) * step;
    node.y += (dy / d) * step;
  }
}

function percentile(sorted, p) {
  if (sorted.length === 0) return null;
  const idx = Math.min(sorted.length - 1, Math.max(0, Math.ceil(p * sorted.length) - 1));
  return sorted[idx];
}

function chooseTarget(node, neighbors, cfg) {
  const candidates = [];
  for (const peer of neighbors) {
    if (!node.known.has(peer.id)) continue;
    if (node.activePeers.has(peer.id)) continue;
    const frames = node.queue.eligibleTo(peer.id, cfg.maxHops).filter((f) => policyAllows(f, peer.id, cfg));
    if (frames.length === 0) continue;
    candidates.push({ peer, frames });
  }
  if (candidates.length === 0) return null;

  if (cfg.policy !== 'optimized' || !cfg.params.targetRanking) return candidates[0];

  node.connectionCount += 1;
  if (node.connectionCount % cfg.params.explorationEvery === 0) {
    return candidates[Math.floor(node.rng() * candidates.length)];
  }
  let best = null;
  let bestScore = -Infinity;
  for (const candidate of candidates) {
    const direct = candidate.frames.some((f) => f.dst === candidate.peer.id) ? 1 : 0;
    const minBudget = Math.min(...candidate.frames.map((f) => (f.type === 'MSG' ? f.relayBudget : 99)));
    const score = direct * 100000 + candidate.frames.length * 1000 + minBudget * 10 + candidate.peer.rssi;
    if (score > bestScore) {
      bestScore = score;
      best = candidate;
    }
  }
  return best;
}

function enqueueAt(node, frame, cfg, now) {
  if (frame.expiresAt <= now) return false;
  if (cfg.policy === 'optimized' && frame.type === 'BCAST' && cfg.params.supersedeBcast) {
    node.queue.supersedeBcast(frame.stage, frame.createdAt);
  }
  return node.queue.enqueue(frame);
}

function transfer(node, peer, frame, now, ctx) {
  ctx.transfers += 1;
  if (peer.seen.has(frame.id, now)) {
    ctx.duplicateTransfers += 1;
    if (frame.type === 'MSG') ctx.msgDuplicateTransfers += 1;
    else if (frame.type === 'BCAST') ctx.bcastDuplicateTransfers += 1;
    else ctx.receiptDuplicateTransfers += 1;
    frame.dups += 1;
    return;
  }
  peer.seen.add(frame.id, frame.expiresAt + 300);

  if (frame.type === 'MSG') {
    if (frame.dst === peer.id) {
      if (!ctx.deliveredIds.has(frame.id)) {
        ctx.deliveredIds.add(frame.id);
        ctx.latencies.push(now - frame.createdAt);
      }
      if (!peer.receiptsSent.has(frame.id)) {
        peer.receiptsSent.add(frame.id);
        const receipt = makeFrame('RECEIPT', peer.id, frame.src, now, ctx.cfg, {
          receiptFor: frame.id,
          expiresAt: now + ctx.cfg.receiptTtlSec,
          relayBudget: ctx.cfg.policy === 'optimized' ? ctx.copyBudget : 0,
        });
        enqueueAt(peer, receipt, ctx.cfg, now);
      }
    } else if (frame.hop < frame.maxHops) {
      const relayed = cloneForRelay(frame, peer.id, ctx.cfg, ctx.cfg.policy);
      enqueueAt(peer, relayed, ctx.cfg, now);
    }
  } else if (frame.type === 'BCAST') {
    ctx.bcastDelivered.add(`${peer.id}:${frame.id}`);
    if (frame.hop < frame.maxHops) {
      const relayed = cloneForRelay(frame, peer.id, ctx.cfg, ctx.cfg.policy);
      enqueueAt(peer, relayed, ctx.cfg, now);
    }
  } else if (frame.type === 'RECEIPT') {
    if (frame.receiptFor) {
      peer.queue.remove(frame.receiptFor);
      node.queue.remove(frame.receiptFor);
    }
    if (frame.dst === peer.id) ctx.receipts += 1;
    if (frame.hop < frame.maxHops) {
      const relayed = cloneForRelay(frame, peer.id, ctx.cfg, ctx.cfg.policy);
      enqueueAt(peer, relayed, ctx.cfg, now);
    }
  }
}

export function simulate(overrides = {}) {
  const cfg = {
    ...DEFAULT_CONFIG,
    ...overrides,
    params: { ...DEFAULT_CONFIG.params, ...(overrides.params ?? {}) },
  };
  const rng = makeRng(cfg.seed);
  const nodesCount = cfg.nodes ?? Math.max(24, Math.min(240, Math.round(cfg.density * 1.2)));
  const side = Math.sqrt((nodesCount * Math.PI * cfg.rangeM * cfg.rangeM) / cfg.density);
  const nodes = [];
  for (let i = 0; i < nodesCount; i += 1) {
    const pos = randomPoint(rng, side);
    nodes.push({
      id: i,
      x: pos.x,
      y: pos.y,
      target: null,
      rng,
      queue: new OutboundQueue(cfg.queueCap, { nodeId: i, policy: cfg.policy, params: cfg.params }),
      seen: new DedupSet(cfg.dedupCap),
      known: new Set(),
      lastIdentity: new Map(),
      receiptsSent: new Set(),
      identityThisWindow: 0,
      identityWindowStart: 0,
      slots: 0,
      activePeers: new Set(),
      connectionCount: 0,
      rssi: -60,
    });
  }

  const ctx = {
    cfg,
    copyBudget: copyBudgetForDensity(cfg.density, cfg.params),
    transfers: 0,
    duplicateTransfers: 0,
    msgDuplicateTransfers: 0,
    bcastDuplicateTransfers: 0,
    receiptDuplicateTransfers: 0,
    connections: 0,
    identityConnections: 0,
    deliveredIds: new Set(),
    latencies: [],
    receipts: 0,
    bcastDelivered: new Set(),
    originated: 0,
  };

  const events = new MinHeap();
  let seq = 0;
  const nextId = () => `m${(seq += 1)}`;

  // Traffic: each node sends a few 1:1 messages to random peers; node 0 broadcasts stage updates.
  const copyBudget = copyBudgetForDensity(cfg.density, cfg.params);
  for (let i = 0; i < nodesCount; i += 1) {
    for (let m = 0; m < cfg.messagesPerNode; m += 1) {
      let dst = i;
      while (dst === i) dst = Math.floor(rng() * nodesCount);
      const frame = makeFrame('MSG', i, dst, 0, cfg, {
        id: nextId(),
        relayBudget: cfg.policy === 'optimized' ? copyBudget : 0,
      });
      nodes[i].queue.enqueue(frame);
      ctx.originated += 1;
    }
  }
  for (let b = 0; b < cfg.broadcasts; b += 1) {
    const at = b * cfg.broadcastIntervalSec;
    const frame = makeFrame('BCAST', 0, BROADCAST_ID, at, cfg, {
      id: `bcast-${b}`,
      stage: 'Main Stage',
      createdAt: at,
    });
    nodes[0].queue.enqueue(frame);
  }

  for (let t = 0; t <= cfg.horizonSec; t += cfg.tickSec) events.push({ t, kind: 'tick' });

  const touched = new Set();
  while (events.size) {
    const ev = events.pop();
    if (!ev || ev.t > cfg.horizonSec) break;
    const now = ev.t;

    if (ev.kind === 'tick') {
      for (const node of nodes) moveNode(node, rng, cfg, side);
      // Discovery + identity reads + data connections.
      const neighborsByNode = new Map();
      for (const node of nodes) {
        const neighbors = [];
        for (const peer of nodes) {
          if (peer.id === node.id) continue;
          const d = distance(node, peer);
          if (d <= cfg.rangeM) {
            peer.rssi = -50 - 20 * Math.log10(Math.max(1, d)) + (rng() - 0.5) * 4;
            neighbors.push(peer);
          }
        }
        neighborsByNode.set(node.id, neighbors);
        node.queue.expire(now);
        node.identityWindowStart = Math.floor(now / 10) * 10;
      }

      for (const node of nodes) {
        const neighbors = neighborsByNode.get(node.id);
        const identityLimit =
          cfg.policy === 'optimized' && cfg.density > cfg.params.midDensityMax
            ? cfg.params.identityPer10sHigh
            : cfg.params.identityPer10sLow;
        if (node.identityWindowStart !== node.identityWindowStartSeen) {
          node.identityWindowStartSeen = node.identityWindowStart;
          node.identityThisWindow = 0;
        }
        // Identity reads first: only to unknown peers, bounded by free slots and the throttle.
        for (const peer of neighbors) {
          if (node.slots >= cfg.slots) break;
          if (node.known.has(peer.id)) continue;
          const last = node.lastIdentity.get(peer.id) ?? -Infinity;
          if (now - last < cfg.identityRefreshSec) continue;
          if (node.identityThisWindow >= identityLimit) break;
          node.lastIdentity.set(peer.id, now);
          node.identityThisWindow += 1;
          node.slots += 1;
          node.activePeers.add(peer.id);
          ctx.connections += 1;
          ctx.identityConnections += 1;
          events.push({ t: now + cfg.identitySec, kind: 'identityEnd', node, peer });
        }
        // Data connections.
        while (node.slots < cfg.slots) {
          const choice = chooseTarget(node, neighbors, cfg);
          if (!choice) break;
          const frames = choice.frames.slice(0, cfg.maxFramesPerConnection);
          const duration = cfg.connectSec + cfg.frameSec * frames.length;
          node.slots += 1;
          node.activePeers.add(choice.peer.id);
          ctx.connections += 1;
          events.push({ t: now + duration, kind: 'connEnd', node, peer: choice.peer, frames });
        }
      }
      touched.add(now);
      continue;
    }

    if (ev.kind === 'identityEnd') {
      ev.node.slots = Math.max(0, ev.node.slots - 1);
      ev.node.activePeers.delete(ev.peer.id);
      ev.node.known.add(ev.peer.id);
      ev.peer.known.add(ev.node.id);
      continue;
    }

    if (ev.kind === 'connEnd') {
      ev.node.slots = Math.max(0, ev.node.slots - 1);
      ev.node.activePeers.delete(ev.peer.id);
      for (const frame of ev.frames) {
        if (frame.expiresAt <= now) continue;
        if (!ev.node.queue.entries.includes(frame)) continue;
        frame.sentTo.add(ev.peer.id);
        if (
          cfg.policy === 'optimized' &&
          (frame.type === 'MSG' || frame.type === 'RECEIPT') &&
          ev.peer.id !== frame.dst
        ) {
          const half = Math.max(1, Math.floor(frame.relayBudget / 2));
          frame.relayBudget = Math.max(0, frame.relayBudget - half);
        }
        transfer(ev.node, ev.peer, frame, now, ctx);
      }
      continue;
    }
  }

  const latencies = [...ctx.latencies].sort((a, b) => a - b);
  const delivered = ctx.deliveredIds.size;
  return {
    policy: cfg.policy,
    density: cfg.density,
    seed: cfg.seed,
    nodes: nodesCount,
    horizonSec: cfg.horizonSec,
    originated: ctx.originated,
    delivered,
    deliveryRatio: ctx.originated ? delivered / ctx.originated : 0,
    latencyP50: percentile(latencies, 0.5),
    latencyP95: percentile(latencies, 0.95),
    connections: ctx.connections,
    identityConnections: ctx.identityConnections,
    connectionsPerDelivered: delivered ? ctx.connections / delivered : null,
    transfers: ctx.transfers,
    duplicateTransfers: ctx.duplicateTransfers,
    msgDuplicateTransfers: ctx.msgDuplicateTransfers,
    bcastDuplicateTransfers: ctx.bcastDuplicateTransfers,
    receiptDuplicateTransfers: ctx.receiptDuplicateTransfers,
    duplicateRate: ctx.transfers ? ctx.duplicateTransfers / ctx.transfers : 0,
    receipts: ctx.receipts,
    bcastDelivered: ctx.bcastDelivered.size,
  };
}

// ---------------------------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------------------------

function fmt(n, digits = 2) {
  return n === null || n === undefined || Number.isNaN(n) ? '-' : Number(n).toFixed(digits);
}

function printTable(rows) {
  const header = [
    'density',
    'policy',
    'delivered',
    'ratio',
    'p50 s',
    'p95 s',
    'conn',
    'conn/msg',
    'dup',
    'dup %',
  ];
  const lines = [header.join('\t')];
  for (const r of rows) {
    lines.push(
      [
        r.density,
        r.policy,
        `${r.delivered}/${r.originated}`,
        fmt(r.deliveryRatio, 3),
        fmt(r.latencyP50, 1),
        fmt(r.latencyP95, 1),
        r.connections,
        fmt(r.connectionsPerDelivered, 1),
        r.duplicateTransfers,
        fmt(r.duplicateRate * 100, 1),
      ].join('\t'),
    );
  }
  console.log(lines.join('\n'));
}

function parseArgs(argv) {
  const opts = {};
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--json') opts.json = true;
    else if (arg === '--density') opts.density = Number(argv[++i]);
    else if (arg === '--seed') opts.seed = Number(argv[++i]);
    else if (arg === '--policy') opts.policy = argv[++i];
    else if (arg === '--horizon') opts.horizonSec = Number(argv[++i]);
    else if (arg === '--nodes') opts.nodes = Number(argv[++i]);
  }
  return opts;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
  const opts = parseArgs(process.argv.slice(2));
  const densities = opts.density ? [opts.density] : DENSITIES;
  const policies = opts.policy ? [opts.policy] : POLICIES;
  const rows = [];
  for (const density of densities) {
    for (const policy of policies) {
      rows.push(simulate({ ...opts, density, policy }));
    }
  }
  if (opts.json) console.log(JSON.stringify(rows, null, 2));
  else printTable(rows);
}
