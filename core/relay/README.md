# `core/relay/` — TE-0 relay simulator

Pure, phone-free, zero-dependency, deterministic model of LinkUp's BLE relay layer
(`docs/research/transport-efficiency.md`, recommendation 0). It measures the current
2-hop store-and-forward code and the TE-1 policy hooks before any app change.

**Scope:** queueing, relay admission, connection scheduling, identity reads, RECEIPT anti-packets,
duplicate suppression, copy budget, queue quotas, superseded-BCAST purge, target ranking, identity
throttling. **Not modelled:** RF/PHY, MTU negotiation, packet loss, iOS background discovery,
UWB/Wi-Fi Aware, crypto cost. See the limits section of the results document.

## Run

```bash
node --test core/relay/sim.test.mjs
node core/relay/sim.mjs                         # baseline vs optimized, density 10/50/200
node core/relay/sim.mjs --density 50 --policy optimized --seed 7
node core/relay/sim.mjs --density 200 --horizon 60 --json
```

`simulate(overrides)` returns one metrics row:

```json
{
  "policy": "optimized",
  "density": 50,
  "delivered": 120,
  "originated": 120,
  "deliveryRatio": 1.0,
  "latencyP50": 4.3,
  "latencyP95": 8.3,
  "connections": 4979,
  "connectionsPerDelivered": 41.5,
  "transfers": 7088,
  "duplicateTransfers": 3665,
  "msgDuplicateTransfers": 0,
  "bcastDuplicateTransfers": 0,
  "receiptDuplicateTransfers": 0,
  "receipts": 119
}
```

## Model

- `nodes = clamp(round(density × 1.2), 24, 240)`; area sized so the expected number of neighbours
  inside `rangeM` is `density`; random-waypoint mobility at `speedMps`.
- Each node originates `messagesPerNode` 1:1 `MSG`s and node 0 sends `broadcasts` stage updates.
- 4 outbound GATT slots per node. A data connection costs `connectSec + frameSec × frames` and
  carries at most `maxFramesPerConnection` frames. Unknown peers need an identity connection first.
- Queue 256 (evict earliest expiry; optimized preserves own/direct classes), dedup 4096,
  `MSG`/`RECEIPT` TTL 3600 s, `BCAST` 1800 s, max 2 hops.
- A `MSG` reaching its destination creates a `RECEIPT`; any node that sees a valid receipt removes
  the acknowledged `MSG` from its queue (anti-packet).
- Policy hooks: `dupSuppressC`, `bcastDupSuppressC`, density copy budget (`copyBudgetLow/Mid/High`),
  queue quotas, `supersedeBcast`, target ranking (`dst → eligible count → copy budget → RSSI`) with
  an exploration slot, and identity-read throttling.
- Every run is a pure function of `seed` + config; `makeRng` is mulberry32.

## Results

See [`docs/research/relay-sim-results.md`](../../docs/research/relay-sim-results.md) for the
baseline-vs-policy table, seed sensitivity, recommended defaults and the model limits. Use the
LOG-v1 counters in [`docs/spec/LOG-v1-counters.md`](../../docs/spec/LOG-v1-counters.md) on real
phones before freezing any constant.
