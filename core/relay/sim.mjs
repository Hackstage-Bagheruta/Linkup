/**
 * TE-0: discrete-event simulator of LinkUp's BLE store-and-forward relay over a synthetic crowd.
 *
 * Relay logic: core/relay/engine.mjs (exact model of RelayEngine.swift/.kt). Connection layer, modelled on
 * the shipping schedulers (docs/research/transport-efficiency.md §2.1–2.2):
 *   - the sender is always the GATT central; ≤ 4 simultaneous outbound connections
 *     (LinkUpBLEManager.swift:56, BleSpec.kt:20);
 *   - a central reads IDENTITY once per new peripheral handle; Android handles rotate about every 15 min
 *     (SPEC.md §4); failed identity connects retry after 5 s (LinkUpBLEManager.swift:58);
 *   - per connection, all frames eligible at connect time are written sequentially, write-with-response;
 *     a disconnect mid-frame loses that frame (SPEC.md §4.4);
 *   - 10 s per-peer cooldown after a session unless a new frame became eligible
 *     (LinkUpBLEManager.swift:57, BleSpec.kt:21); failure backoff 3/6/12 s (OutboundRetryPolicy.kt);
 *   - baseline target choice is "whoever shows up": scan callbacks in arbitrary order, no ranking.
 * Timings (connect, identity read, per-chunk write) are UNMEASURED placeholders (research §9): results are
 * for comparing policies against each other, not absolute predictions.
 *
 * Deterministic for a given seed. Pure JS, no dependencies.
 */

import { BASELINE_POLICY, BROADCAST_ID, RELAY_CONSTANTS, RelayNode } from './engine.mjs';
import { BASELINE_SCHED } from './policies.mjs';

export const DEFAULT_TIMING = Object.freeze({
  scanTickSec: 1,
  connectSec: 0.6, // connect + service discovery + MTU (placeholder)
  identitySec: 0.25, // IDENTITY read (placeholder)
  chunkSec: 0.05, // one write-with-response round trip (placeholder)
  chunkPayload: 181, // W = min(MTU 185 − 3, 512) − 4-byte chunk header (SPEC.md §4.3)
  maxConnections: 4,
  cooldownSec: 10,
  unknownRetrySec: 5,
  failureBackoffSec: [3, 6, 12],
  sampleNeighbours: 32, // scan callbacks considered per tick (a phone does not react to every advert at once)
});

export const DEFAULT_CROWD = Object.freeze({
  neighbours: 50, // mean LinkUp phones within radio range
  nodes: null, // default max(60, 3 × neighbours)
  rangeM: 20,
  staticShare: 0.5, // watching a stage: jitter only
  walkSpeedMps: 0.8,
  turnEverySec: 30,
  offlineShare: 0.15, // app backgrounded / pocketed iPhone, in blocks
  offlineBlockSec: 60,
  androidShare: 0.65,
  rotateSec: 900,
  txPowerDbm: -59,
  pathLossN: 2.2,
  rssiNoiseDb: 4,
});

export const DEFAULT_TRAFFIC = Object.freeze({
  durationSec: 900,
  trafficUntilSec: 600, // new MSGs only before this, so late messages still get time to arrive
  msgPerNodePerMin: 0.1,
  msgBytes: 330, // 280 B chat payload + header
  receiptBytes: 72,
  bcastBytes: 260,
  stages: 3,
  stageUpdateEverySec: 120,
});

// ---------------------------------------------------------------------------------------------------------
// Utilities

export function mulberry32(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

export function percentile(sorted, p) {
  if (!sorted.length) return null;
  const idx = Math.min(sorted.length - 1, Math.max(0, Math.ceil(p * sorted.length) - 1));
  return sorted[idx];
}

class EventHeap {
  constructor() {
    this.a = [];
    this.seq = 0;
  }
  push(t, ev) {
    const node = { t, s: this.seq++, ev };
    const a = this.a;
    a.push(node);
    let i = a.length - 1;
    while (i > 0) {
      const p = (i - 1) >> 1;
      if (less(a[p], a[i])) break;
      [a[p], a[i]] = [a[i], a[p]];
      i = p;
    }
  }
  pop() {
    const a = this.a;
    const top = a[0];
    const last = a.pop();
    if (a.length) {
      a[0] = last;
      let i = 0;
      for (;;) {
        const l = 2 * i + 1;
        const r = l + 1;
        let m = i;
        if (l < a.length && less(a[l], a[m])) m = l;
        if (r < a.length && less(a[r], a[m])) m = r;
        if (m === i) break;
        [a[m], a[i]] = [a[i], a[m]];
        i = m;
      }
    }
    return top;
  }
  get size() {
    return this.a.length;
  }
}
function less(x, y) {
  return x.t < y.t || (x.t === y.t && x.s < y.s);
}

// ---------------------------------------------------------------------------------------------------------
// Synthetic crowd trace

/**
 * Nodes on a torus sized so the mean number of phones within `rangeM` is `neighbours`:
 * side = sqrt(N·π·R² / k). Half the crowd is static (stage audience), half walks with random turns.
 * Each node is offline (backgrounded) for `offlineShare` of the time in blocks; Android handles rotate.
 */
export function makeCrowd(crowdOpts, rand) {
  const c = { ...DEFAULT_CROWD, ...crowdOpts };
  const n = c.nodes ?? Math.max(60, 3 * c.neighbours);
  const side = Math.sqrt((n * Math.PI * c.rangeM * c.rangeM) / c.neighbours);
  const nodes = [];
  for (let i = 0; i < n; i++) {
    const heading = rand() * 2 * Math.PI;
    nodes.push({
      i,
      x: rand() * side,
      y: rand() * side,
      walking: rand() >= c.staticShare,
      vx: Math.cos(heading) * c.walkSpeedMps,
      vy: Math.sin(heading) * c.walkSpeedMps,
      online: rand() >= c.offlineShare,
      android: rand() < c.androidShare,
      rotatePhase: rand() * c.rotateSec,
    });
  }
  return { c, n, side, nodes };
}

function torusDelta(a, b, side) {
  let d = b - a;
  if (d > side / 2) d -= side;
  else if (d < -side / 2) d += side;
  return d;
}

export function distance(crowd, a, b) {
  const dx = torusDelta(a.x, b.x, crowd.side);
  const dy = torusDelta(a.y, b.y, crowd.side);
  return Math.hypot(dx, dy);
}

function stepCrowd(crowd, dt, t, rand) {
  const { c, side } = crowd;
  const toggleP = dt / c.offlineBlockSec;
  for (const nd of crowd.nodes) {
    if (nd.walking) {
      if (rand() < dt / c.turnEverySec) {
        const h = rand() * 2 * Math.PI;
        nd.vx = Math.cos(h) * c.walkSpeedMps;
        nd.vy = Math.sin(h) * c.walkSpeedMps;
      }
      nd.x = (nd.x + nd.vx * dt + side) % side;
      nd.y = (nd.y + nd.vy * dt + side) % side;
    } else {
      nd.x = (nd.x + (rand() - 0.5) * 0.2 + side) % side;
      nd.y = (nd.y + (rand() - 0.5) * 0.2 + side) % side;
    }
    // Two-state churn with stationary share `offlineShare` and mean offline block `offlineBlockSec`.
    if (nd.online) {
      if (rand() < (toggleP * c.offlineShare) / (1 - c.offlineShare)) nd.online = false;
    } else if (rand() < toggleP) nd.online = true;
  }
  buildGrid(crowd);
  crowd.t = t;
}

function buildGrid(crowd) {
  const cell = crowd.c.rangeM;
  const cells = Math.max(1, Math.floor(crowd.side / cell));
  crowd.cells = cells;
  crowd.cellSize = crowd.side / cells;
  const grid = new Array(cells * cells);
  for (let i = 0; i < grid.length; i++) grid[i] = [];
  for (const nd of crowd.nodes) {
    const cx = Math.min(cells - 1, Math.floor(nd.x / crowd.cellSize));
    const cy = Math.min(cells - 1, Math.floor(nd.y / crowd.cellSize));
    grid[cy * cells + cx].push(nd);
  }
  crowd.grid = grid;
}

/** Online nodes within range of `nd` (excluding itself), with distance. */
export function neighboursOf(crowd, nd) {
  const { cells, cellSize, grid } = crowd;
  const out = [];
  const cx = Math.min(cells - 1, Math.floor(nd.x / cellSize));
  const cy = Math.min(cells - 1, Math.floor(nd.y / cellSize));
  const span = cells < 3 ? 0 : 1;
  const seen = new Set();
  for (let dy = -span; dy <= span; dy++) {
    for (let dx = -span; dx <= span; dx++) {
      const gx = (cx + dx + cells) % cells;
      const gy = (cy + dy + cells) % cells;
      const key = gy * cells + gx;
      if (seen.has(key)) continue;
      seen.add(key);
      for (const o of grid[key]) {
        if (o === nd || !o.online) continue;
        const d = distance(crowd, nd, o);
        if (d <= crowd.c.rangeM) out.push({ node: o, d });
      }
    }
  }
  if (cells < 3) {
    // Tiny areas: the grid wraps onto itself, so fall back to a full scan.
    out.length = 0;
    for (const o of crowd.nodes) {
      if (o === nd || !o.online) continue;
      const d = distance(crowd, nd, o);
      if (d <= crowd.c.rangeM) out.push({ node: o, d });
    }
  }
  return out;
}

function rssiAt(crowd, d, rand) {
  const { txPowerDbm, pathLossN, rssiNoiseDb } = crowd.c;
  const g = Math.sqrt(-2 * Math.log(Math.max(rand(), 1e-12))) * Math.cos(2 * Math.PI * rand());
  return txPowerDbm - 10 * pathLossN * Math.log10(Math.max(d, 0.5)) + g * rssiNoiseDb;
}

function connectFailProb(crowd, d) {
  return 0.03 + 0.5 * Math.pow(d / crowd.c.rangeM, 4);
}

// ---------------------------------------------------------------------------------------------------------
// Simulation

export function runSim(opts = {}) {
  const seed = opts.seed ?? 1;
  const rand = mulberry32(seed);
  const timing = { ...DEFAULT_TIMING, ...opts.timing };
  const traffic = { ...DEFAULT_TRAFFIC, ...opts.traffic };
  const enginePolicy = opts.policy?.engine ?? BASELINE_POLICY;
  const sched = { ...BASELINE_SCHED, ...(opts.policy?.sched ?? {}) };
  const crowd = makeCrowd(opts.crowd ?? {}, rand);
  buildGrid(crowd);

  const ids = crowd.nodes.map((nd) => `n${nd.i}`);
  let msgSeq = 0;
  const newMsgId = () => `m${++msgSeq}`;
  const engines = crowd.nodes.map((nd) => new RelayNode(ids[nd.i], { policy: enginePolicy, newMsgId }));
  const byId = new Map(ids.map((id, i) => [id, i]));
  const organizer = 0;
  crowd.nodes[organizer].walking = false;
  crowd.nodes[organizer].online = true;

  const st = crowd.nodes.map(() => ({
    active: 0, // outbound sessions in progress
    busyWith: new Set(), // peers with a session in progress
    known: new Set(), // handles whose IDENTITY we read
    lastDisc: new Map(), // peer → time of last session end
    retryAt: new Map(), // handle or peer → earliest retry after a failure
    fails: new Map(),
    lastIdentityAt: -Infinity,
    density: 0,
  }));

  const m = {
    connections: 0,
    identityConnections: 0,
    failedConnections: 0,
    transfers: 0,
    dupTransfers: 0,
    msgTransfers: 0,
    abortedFrames: 0,
  };
  const msgs = new Map(); // msgId → { src, dst, t0, deliveredAt, receiptAt }
  const bcasts = new Map(); // msgId → { stage, t0 }
  const latestStage = crowd.nodes.map(() => new Map()); // node → stage → newest created_at received
  const receiptOf = new Map(); // receipt msgId → original msgId

  const heap = new EventHeap();
  const handleOf = (peerIdx, t) => {
    const nd = crowd.nodes[peerIdx];
    if (!nd.android) return `${peerIdx}`;
    return `${peerIdx}@${Math.floor((t + nd.rotatePhase) / crowd.c.rotateSec)}`;
  };

  // Seed events.
  heap.push(timing.scanTickSec, { k: 'move' });
  for (let i = 0; i < crowd.n; i++) heap.push(rand() * timing.scanTickSec, { k: 'tick', i });
  const msgRate = traffic.msgPerNodePerMin / 60;
  for (let i = 1; i < crowd.n; i++) {
    let t = -Math.log(Math.max(rand(), 1e-12)) / msgRate;
    while (t < traffic.trafficUntilSec) {
      heap.push(t, { k: 'msg', i });
      t += -Math.log(Math.max(rand(), 1e-12)) / msgRate;
    }
  }
  for (let t = 5; t < traffic.trafficUntilSec; t += traffic.stageUpdateEverySec) {
    for (let s = 0; s < traffic.stages; s++) heap.push(t + s, { k: 'bcast', stage: s });
  }

  const ctxFor = (i, now) => ({ density: st[i].density, now });

  function originateMsg(i, now) {
    let j = Math.floor(rand() * (crowd.n - 1)) + 1;
    if (j === i) j = j === crowd.n - 1 ? 1 : j + 1;
    const frame = {
      msgId: newMsgId(),
      type: 'MSG',
      needsReceipt: true,
      hop: 0,
      maxHops: RELAY_CONSTANTS.maxHops,
      src: ids[i],
      dst: ids[j],
      trace: [],
      createdAt: now,
      ttl: RELAY_CONSTANTS.msgTtlSec,
      bytes: traffic.msgBytes,
    };
    msgs.set(frame.msgId, { src: i, dst: j, t0: now, deliveredAt: null, receiptAt: null });
    engines[i].originate(frame, now);
  }

  function originateBcast(stage, now) {
    const frame = {
      msgId: newMsgId(),
      type: 'BCAST',
      hop: 0,
      maxHops: RELAY_CONSTANTS.maxHops,
      src: ids[organizer],
      dst: BROADCAST_ID,
      trace: [],
      createdAt: now,
      ttl: RELAY_CONSTANTS.bcastTtlSec,
      stage,
      bytes: traffic.bcastBytes,
    };
    bcasts.set(frame.msgId, { stage, t0: now });
    engines[organizer].originate(frame, now);
  }

  function chunksOf(frame) {
    return Math.max(1, Math.ceil((frame.bytes ?? 64) / timing.chunkPayload));
  }

  function canConnect(i, j, now) {
    const s = st[i];
    if (s.busyWith.has(j)) return false;
    const retry = s.retryAt.get(j);
    if (retry !== undefined && now < retry) return false;
    return true;
  }

  function cooldownOk(i, j, now, eligible) {
    const last = st[i].lastDisc.get(j);
    if (last === undefined || now - last >= timing.cooldownSec) return true;
    return eligible.some((e) => e.enqueuedAt > last); // a new frame became eligible since the last session
  }

  function tick(i, now) {
    const nd = crowd.nodes[i];
    const s = st[i];
    const nbrs = nd.online ? neighboursOf(crowd, nd) : [];
    s.density = nbrs.length;
    let free = timing.maxConnections - s.active;
    if (!nd.online || free <= 0 || !nbrs.length) return;

    // Scan callbacks this tick, in arbitrary order (shipping code reacts as adverts arrive).
    for (let a = nbrs.length - 1; a > 0; a--) {
      const b = Math.floor(rand() * (a + 1));
      [nbrs[a], nbrs[b]] = [nbrs[b], nbrs[a]];
    }
    const sample = nbrs.slice(0, timing.sampleNeighbours);
    const ctx = ctxFor(i, now);
    const data = [];
    const unknown = [];
    let picks;
    if (!sched.rank) {
      // Shipping behaviour: react to scan callbacks in arrival order until the slots are full.
      picks = [];
      for (const { node: o, d } of sample) {
        if (picks.length >= free) break;
        const j = o.i;
        if (!canConnect(i, j, now)) continue;
        const h = handleOf(j, now);
        if (!s.known.has(h)) {
          const retry = s.retryAt.get(h);
          if (retry === undefined || now >= retry) picks.push({ j, d, h, identity: true });
          continue;
        }
        const last = s.lastDisc.get(j);
        const since = last !== undefined && now - last < timing.cooldownSec ? last : -Infinity;
        if (engines[i].hasEligible(ids[j], now, ctx, since)) picks.push({ j, d, h, identity: false });
      }
    }
    for (const { node: o, d } of sched.rank ? sample : []) {
      const j = o.i;
      if (!canConnect(i, j, now)) continue;
      const h = handleOf(j, now);
      if (!s.known.has(h)) {
        const retry = s.retryAt.get(h);
        if (retry === undefined || now >= retry) unknown.push({ j, d, h, identity: true });
        continue;
      }
      const eligible = engines[i].eligible(ids[j], now, ctx);
      if (!eligible.length || !cooldownOk(i, j, now, eligible)) continue;
      data.push({ j, d, h, identity: false, eligible });
    }

    if (sched.rank) {
      for (const c of data) {
        c.rssi = rssiAt(crowd, c.d, rand);
        c.hasDst = c.eligible.some((e) => e.frame.dst === ids[c.j]);
      }
      const floor = sched.rssiFloorDbm ?? -Infinity;
      const strong = data.filter((c) => c.hasDst || c.rssi >= floor);
      const weak = data.filter((c) => !(c.hasDst || c.rssi >= floor));
      strong.sort((x, y) => (y.hasDst - x.hasDst) || (y.eligible.length - x.eligible.length) || (y.rssi - x.rssi));
      const explore = Math.min(sched.explorationSlots ?? 0, free);
      picks = strong.slice(0, Math.max(0, free - explore));
      const rest = strong.slice(picks.length).concat(weak);
      for (let e = 0; e < explore && rest.length; e++) picks.push(rest.splice(Math.floor(rand() * rest.length), 1)[0]);
      // Identity reads fill remaining slots, strongest first, throttled at high density.
      for (const c of unknown) c.rssi = rssiAt(crowd, c.d, rand);
      unknown.sort((x, y) => y.rssi - x.rssi);
      const thr = sched.identityThrottle;
      const throttled = thr && s.density >= thr.density;
      for (const c of unknown) {
        if (picks.length >= free) break;
        if (throttled && now - s.lastIdentityAt < thr.minIntervalSec) break;
        picks.push(c);
        if (throttled) s.lastIdentityAt = now;
      }
    }

    for (const c of picks) {
      if (free <= 0) break;
      startSession(i, c, now);
      free--;
    }
  }

  function startSession(i, c, now) {
    const s = st[i];
    s.active++;
    s.busyWith.add(c.j);
    m.connections++;
    if (c.identity) m.identityConnections++;
    const d = distance(crowd, crowd.nodes[i], crowd.nodes[c.j]);
    const fail = rand() < connectFailProb(crowd, d);
    const ready = now + timing.connectSec + (c.identity ? timing.identitySec : 0);
    heap.push(ready, { k: 'connected', i, j: c.j, h: c.h, identity: c.identity, fail });
  }

  function endSession(i, j, now, failed, key) {
    const s = st[i];
    s.active--;
    s.busyWith.delete(j);
    s.lastDisc.set(j, now);
    if (failed) {
      m.failedConnections++;
      const f = (s.fails.get(key) ?? 0) + 1;
      s.fails.set(key, f);
      const backoff = key === j ? timing.failureBackoffSec[Math.min(f, timing.failureBackoffSec.length) - 1] : timing.unknownRetrySec;
      s.retryAt.set(key, now + backoff);
    } else {
      s.fails.delete(key);
    }
  }

  function inRange(i, j) {
    const a = crowd.nodes[i];
    const b = crowd.nodes[j];
    return a.online && b.online && distance(crowd, a, b) <= crowd.c.rangeM;
  }

  function connected(ev, now) {
    const { i, j, h, identity } = ev;
    if (ev.fail || !inRange(i, j)) {
      endSession(i, j, now, true, identity ? h : j);
      return;
    }
    if (identity) st[i].known.add(h);
    // Frames eligible at connect time, written sequentially (dst first, then insertion order).
    const list = engines[i].eligible(ids[j], now, ctxFor(i, now)).map((e) => e.frame);
    if (!list.length) {
      endSession(i, j, now, false, j);
      return;
    }
    heap.push(now + chunksOf(list[0]) * timing.chunkSec, { k: 'frame', i, j, list, idx: 0 });
  }

  function frameDone(ev, now) {
    const { i, j, list, idx } = ev;
    if (!inRange(i, j)) {
      m.abortedFrames++;
      endSession(i, j, now, true, j);
      return;
    }
    const frame = list[idx];
    // Still eligible? (a RECEIPT may have purged it, or it expired mid-session)
    if (engines[i].queue.some((e) => e.frame.msgId === frame.msgId)) {
      m.transfers++;
      if (frame.type === 'MSG') m.msgTransfers++;
      const r = engines[j].receive(frame, now);
      if (r.outcome === 'drop:duplicate') m.dupTransfers++;
      if (r.delivered) recordDelivery(j, frame, now);
      engines[i].markSent(frame.msgId, ids[j]);
    }
    const next = idx + 1;
    if (next < list.length) heap.push(now + chunksOf(list[next]) * timing.chunkSec, { k: 'frame', i, j, list, idx: next });
    else endSession(i, j, now, false, j);
  }

  function recordDelivery(j, frame, now) {
    if (frame.type === 'MSG') {
      const rec = msgs.get(frame.msgId);
      if (rec && rec.deliveredAt === null && rec.dst === j) rec.deliveredAt = now;
      return;
    }
    if (frame.type === 'BCAST') {
      const prev = latestStage[j].get(frame.stage) ?? -Infinity;
      if (frame.createdAt > prev) latestStage[j].set(frame.stage, frame.createdAt);
      return;
    }
    if (frame.type === 'RECEIPT') {
      const rec = msgs.get(frame.ackOf);
      if (rec && rec.receiptAt === null && rec.src === j) rec.receiptAt = now;
    }
  }

  while (heap.size) {
    const { t, ev } = heap.pop();
    if (t > traffic.durationSec) break;
    switch (ev.k) {
      case 'move':
        stepCrowd(crowd, timing.scanTickSec, t, rand);
        heap.push(t + timing.scanTickSec, ev);
        break;
      case 'tick':
        tick(ev.i, t);
        heap.push(t + timing.scanTickSec, ev);
        break;
      case 'msg':
        originateMsg(ev.i, t);
        break;
      case 'bcast':
        originateBcast(ev.stage, t);
        break;
      case 'connected':
        connected(ev, t);
        break;
      case 'frame':
        frameDone(ev, t);
        break;
      default:
        throw new Error(`unknown event ${ev.k}`);
    }
  }

  // Metrics
  const all = [...msgs.values()];
  const delivered = all.filter((r) => r.deliveredAt !== null);
  const lat = delivered.map((r) => r.deliveredAt - r.t0).sort((a, b) => a - b);
  const within60 = lat.filter((x) => x <= 60).length;
  const receipts = all.filter((r) => r.receiptAt !== null);
  const ttr = receipts.map((r) => r.receiptAt - r.t0).sort((a, b) => a - b);
  const bc = [...bcasts.values()];
  // A node counts as covered for an update if it received that update or a newer one for the same stage.
  const coveredBy = (b) =>
    latestStage.reduce((c, mp, idx) => c + (idx !== organizer && (mp.get(b.stage) ?? -Infinity) >= b.t0 ? 1 : 0), 0);
  const coverage = bc.length ? bc.reduce((s, b) => s + coveredBy(b) / (crowd.n - 1), 0) / bc.length : null;
  const evictedOwn = engines.reduce((s, e) => s + e.stats.evictedOwn, 0);
  const msgCount = all.length || 1;
  const round = (x, d = 3) => (x === null ? null : Math.round(x * 10 ** d) / 10 ** d);
  return {
    policy: enginePolicy.name + (sched.rank ? '+rank' : ''),
    seed,
    nodes: crowd.n,
    neighbours: crowd.c.neighbours,
    msgs: all.length,
    deliveryRatio: round(delivered.length / msgCount),
    delivered60s: round(within60 / msgCount),
    latencyP50: round(percentile(lat, 0.5), 1),
    latencyP95: round(percentile(lat, 0.95), 1),
    receiptRatio: round(receipts.length / msgCount),
    timeToReceiptP50: round(percentile(ttr, 0.5), 1),
    bcastCoverage: round(coverage),
    connectionsPerMsg: round(m.connections / msgCount, 1),
    dataConnectionsPerMsg: round((m.connections - m.identityConnections) / msgCount, 1),
    identityShare: round(m.identityConnections / Math.max(1, m.connections)),
    transfersPerMsg: round(m.transfers / msgCount, 1),
    msgTransfersPerMsg: round(m.msgTransfers / msgCount, 1),
    dupTransferShare: round(m.dupTransfers / Math.max(1, m.transfers)),
    failedConnectionShare: round(m.failedConnections / Math.max(1, m.connections)),
    abortedFrames: m.abortedFrames,
    evictedOwn,
    raw: m,
  };
}
