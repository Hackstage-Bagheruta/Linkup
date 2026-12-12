# Relay simulator results (TE-0)

Task `ffe8ec81`, from `docs/research/transport-efficiency.md` recommendation 0: **measure before tuning**.
This is a deterministic, phone-free model of the current relay layer and the TE-1 policy hooks. It is not a
packet-level or RF measurement; every number below is **[calc]** from the model in `core/relay/sim.mjs`.

Reproduce:

```bash
node --test core/relay/sim.test.mjs
node core/relay/sim.mjs --seed 7            # densities 10 / 50 / 200, baseline vs optimized
node core/relay/sim.mjs --density 50 --policy optimized --seed 7 --json
```

## 1. Model

| Item | Value |
|---|---|
| Traffic | 2 × 1:1 `MSG` per node to a random peer, 2 organiser `BCAST` stage updates (same stage, 60 s apart) |
| Horizon | 180 s, 1 s scan ticks, 0.7 m/s random-waypoint mobility, 20 m radio range |
| Nodes | `clamp(round(density × 1.2), 24, 240)`; area sized so the mean degree is the requested density |
| Radio | 4 outbound GATT slots, connect 0.25 s + 0.02 s/frame, max 24 frames per connection |
| Protocol | 2-hop store-and-forward flooding, `sent_to` per frame, queue 256, dedup 4096, `MSG`/`RECEIPT` TTL 3600 s, `BCAST` 1800 s, RECEIPT anti-packet |
| Identity | One read per unknown peer per 900 s; 8 reads/10 s at low density, 1/10 s at >100 neighbours (optimized) |
| Policies | `baseline` = current code; `optimized` = TE-1 hooks, parameters in §4 |
| Seed | PRNG drives movement, RSSI noise, destinations and identity timing |

Policy hooks exercised: duplicate-counter suppression (`dupSuppressC`), density-shrinking copy budget,
queue quotas (own > direct > relay), superseded-BCAST purge, target ranking (destination, eligible count,
copy budget, RSSI) with an exploration slot, and identity-read throttling. Receipts use the same duplicate
suppression and copy budget as `MSG`.

## 2. Results — seed 7 (the full table the task asks for)

| Neighbours | Policy | Delivered | Ratio | p50 (s) | p95 (s) | GATT connections | Conn / delivered MSG | Duplicate transfers | Duplicate % |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 10 | baseline | 48/48 | 1.000 | 4.6 | 11.7 | 2,196 | 45.8 | 8,089 | 83.0 |
| 10 | optimized | 48/48 | 1.000 | 3.3 | 20.3 | 1,337 | 27.9 | 1,232 | 58.5 |
| 50 | baseline | 120/120 | 1.000 | 17.7 | 45.7 | 18,542 | 154.5 | 138,745 | 92.5 |
| 50 | optimized | 120/120 | 1.000 | 4.3 | 8.3 | 4,979 | 41.5 | 3,665 | 51.7 |
| 200 | baseline | 248/480 | 0.517 | 73.3 | 172.3 | 120,804 | 487.1 | 891,289 | 92.6 |
| 200 | optimized | 480/480 | 1.000 | 23.4 | 68.3 | 8,173 | 17.0 | 2,018 | 21.7 |

## 3. Seed sensitivity — mean of seeds 7, 11, 23

| Neighbours | Policy | Ratio | p50 (s) | p95 (s) | Connections | Conn / delivered MSG | Duplicate transfers |
|---:|---|---:|---:|---:|---:|---:|---:|
| 10 | baseline | 1.000 | 4.1 | 11.9 | 2,116 | 44.1 | 8,143 |
| 10 | optimized | 1.000 | 3.3 | 17.0 | 1,325 | 27.6 | 1,252 |
| 50 | baseline | 1.000 | 16.9 | 49.4 | 18,433 | 153.6 | 139,644 |
| 50 | optimized | 1.000 | 4.3 | 9.3 | 4,969 | 41.4 | 3,600 |
| 200 | baseline | 0.540 | 68.2 | 170.8 | 119,956 | 463.2 | 884,027 |
| 200 | optimized | 0.934 | 25.4 | 79.0 | 8,269 | 18.6 | 2,111 |

## 4. Recommended default parameters (for TE-1)

| Parameter | Default | Why |
|---|---:|---|
| `dupSuppressC` (`MSG`/`RECEIPT`) | 2 | Stops offering a relay copy to non-destination peers after two duplicate receptions. |
| `bcastDupSuppressC` | 3 | Gentler for `BCAST`; it must keep reaching new nodes. |
| Copy budget `L` | 4 if ≤30 neighbours, 2 if ≤100, 1 above | Halves the budget on each non-destination hand-off; stops flooding in dense crowds. |
| Queue share | own 50 %, direct 30 %, relay 20 % | A user's own fresh message is never evicted by relayed traffic. |
| Superseded `BCAST` purge | on | Remove older queued stage updates for the same stage when a newer one arrives. |
| Target ranking | destination → eligible count → copy budget → RSSI | Direct delivery first; one in four connections is an exploration pick. |
| Identity reads | 8/10 s at low density, 1/10 s above 100 neighbours | Identity connections dominate dense crowds. |
| Exploration | every 4th data connection | Keeps weak-but-unique links reachable. |

## 5. Reading the numbers

- **Density 10:** delivery is already 100 %. The optimized policy cuts connections by ~37 % and duplicate
  transfers by ~85 %, but p95 latency rises (11.7 → 20.3 s) because fewer copies are in flight. At low density,
  keep `L = 4` and consider disabling the harshest suppression if latency matters more than capacity.
- **Density 50:** the current code spends ~154 connections per delivered message and 92.5 % of transfers are
  duplicates. The policy set lowers that to ~42 connections and 8.3 s p95, with 100 % delivery.
- **Density 200:** the current queue/connection budget collapses to 51.7 % delivery (seed 7) / 54 % (3-seed mean),
  with ~487 connections per delivered message. The optimized policy keeps 93–100 % delivery and ~17–19
  connections per delivered message. This is the regime the transport research warned about.
- **Cost is connections, not bytes:** the duplicate-transfer and connection counts move together; both are
  dominated by the current "offer every frame to every peer" rule.

## 6. Limits (do not treat as production numbers)

- High-level contact model: one connection carries up to 24 frames instantly at the end of a fixed duration.
  Real BLE discovery, MTU negotiation, write-with-response and controller scheduling are not modelled.
- Identity reads optimistically mark both phones as knowing each other. Real BLE `IDENTITY` is read by the
  central; the peripheral may not learn the central's identity until it is the central in a later connection.
- No iOS background/overflow-area behaviour, no Android screen-off scan throttling, no UWB/Wi-Fi Aware,
  no encryption or signature CPU cost, and no packet loss on the air.
- Results are for the synthetic traffic above. Use the LOG-v1 counters in
  [`docs/spec/LOG-v1-counters.md`](../spec/LOG-v1-counters.md) at the next physical multi-phone run before
  freezing any TE-1 constant.
