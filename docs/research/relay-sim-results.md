# Relay simulator results (TE-0)

**Task:** `ffe8ec81` TE-0. **Background:** `docs/research/transport-efficiency.md` §2, §4, §8.
**Code:** `core/relay/` (engine `engine.mjs`, TE-1 policies `policies.mjs`, simulator `sim.mjs`, runner `run_sim.mjs`, tests `relay.test.mjs`). **Raw numbers:** `core/relay/results.json`.
**No app or wire change.** Everything here is a model. The connection timings are unmeasured placeholders, so read the table as *policy A vs policy B*, not as absolute predictions.

## How to run

```bash
node --test core/relay/*.test.mjs        # 17 tests, < 1 s (Node 24: list the files, `node --test core/relay` errors)
node core/relay/run_sim.mjs --quick      # 10/50 neighbours, 1 seed, about a minute
node core/relay/run_sim.mjs --densities 10,50 --seeds 1,2,3 --workers 6
node core/relay/run_sim.mjs --densities 200 --seeds 1 --workers 3   # about 3 min per run
```

## What is modelled

- **Relay engine:** an exact model of today's `RelayEngine.swift/.kt`. The `engine.mjs` header cites `file:line` for each rule. It covers:
  - 2-hop flooding (relay iff `dst` ≠ me, `hop < max_hops`, me ∉ `src`/trace);
  - eligibility (`sent_to`, src, trace; hop-2 `MSG`/`RECEIPT` only to `dst`, while hop-2 `BCAST` goes to everyone);
  - dst-first ordering;
  - a 256-frame queue with one entry per `msg_id` and soonest-expiry eviction (own or relayed);
  - a 4096-entry dedup set with expiry + 300 s;
  - the `RECEIPT` anti-packet.
- **Connection layer:**
  - the sender is always the central, with ≤ 4 outbound connections;
  - an `IDENTITY` read on each new peripheral handle (Android handles rotate about every 15 min);
  - frames eligible at connect time are written sequentially, and a mid-frame disconnect loses the frame;
  - 10 s per-peer cooldown unless a new frame became eligible;
  - failure backoff of 3/6/12 s, and a 5 s retry for unknown peripherals;
  - baseline target choice is scan-callback order.
- **Placeholder timings:** connect 0.6 s, identity read 0.25 s, one chunk 0.05 s. The connect failure probability grows with distance.
- **Crowd:**
  - N = max(60, 3k) phones on a torus sized for k = 10 / 50 / 200 phones in a 20 m radio range;
  - half the phones are static (stage audience) and half walk at 0.8 m/s with random turns;
  - each phone is offline (backgrounded) 15 % of the time, in about 60 s blocks;
  - 65 % are Android (handle rotation).
- **Traffic:**
  - every phone sends a 330 B chat `MSG` (needs `RECEIPT`) to a random phone at 0.1/min for the first 600 s;
  - an organizer phone sends stage updates (`BCAST`, 3 stages, every 120 s);
  - the run lasts 900 s.

## Metrics

- **Delivered (≤ 60 s):** share of `MSG` that reached `dst` by the end of the run, and within 60 s.
- **Latency p50 / p95:** origination → `dst`. **Time to RECEIPT p50:** origination → `RECEIPT` back at the sender.
- **BCAST coverage:** per stage update, the share of phones holding it *or a newer update for the same stage* at the end.
- **Connections / msg:** all outbound connection attempts (identity reads included) ÷ chat messages sent. **Transfers / msg:** all frames fully written ÷ chat messages sent.
- **Duplicate transfers:** share of transfers the receiver already had. **Failed connects:** share of attempts that failed or broke mid-session.
- **Own frames evicted:** a phone's own frames pushed out of its full queue, summed over all phones.

## Policies (`core/relay/policies.mjs`)

| Preset | Research § | What it does |
|---|---|---|
| `baseline` | §2.2 | Today's behaviour. |
| `suppress` | §4.1 | After C = 2 duplicate receptions of a `msg_id` we hold as a relay copy, offer it only to its `dst`. For `BCAST`, C = 4. |
| `budget` | §4.2–4.3 | A hop-1 relay copy goes to at most L non-`dst` peers. L falls linearly from 4 at ≤ 10 nearby phones to 1 at ≥ 50. Relayed `BCAST` is unlimited below 50 nearby phones, then capped at log₂(density). |
| `queue` | §4.3–4.4 | Purge queued stage updates superseded by a newer one for the same stage. Eviction order: other relayed < waiting-for-`dst` < own, and own frames are never evicted for relayed ones. Per-`src_id` cap of 16 relayed frames. |
| `sched` | §4.5–4.6 | Rank connection targets: `dst` first, then most offerable frames, then RSSI ≥ −88 dBm, with 1 of 4 slots for exploration. Identity reads go strongest-first, throttled to 1 per 2.5 s at ≥ 30 nearby phones. |
| `te1` | all | `suppress` + `budget` + `queue` + `sched`. |
| `te1_l2` | all | `te1` with L = 2 (not 1) in dense crowds. |
| `te1_l2_nothrottle` | all | `te1_l2` without the identity-read throttle (ranking kept). |

## Results

| Neighbours | Policy | Seeds | Delivered (≤ 60 s) | Latency p50 / p95 (s) | Time to RECEIPT p50 (s) | BCAST coverage | Connections / msg | Transfers / msg | Duplicate transfers | Failed connects | Own frames evicted |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 10 | baseline | 3 | 100.0 % (80.0 %) | 12.5 / 122.8 | 22.3 | 100.0 % | 293 | 643 | 83.2 % | 30.6 % | 0 |
| 10 | suppress | 3 | 100.0 % (83.2 %) | 10.0 / 119.6 | 20.8 | 100.0 % | 299 | 436 | 76.0 % | 30.3 % | 0 |
| 10 | budget | 3 | 100.0 % (84.4 %) | 15.5 / 127.6 | 25.9 | 100.0 % | 311 | 404 | 79.5 % | 28.8 % | 0 |
| 10 | queue | 3 | 100.0 % (82.2 %) | 10.7 / 138.2 | 19.7 | 100.0 % | 298 | 609 | 82.3 % | 30.7 % | 0 |
| 10 | sched | 3 | 100.0 % (85.9 %) | 9.9 / 90.7 | 19.0 | 100.0 % | 297 | 653 | 83.5 % | 31.0 % | 0 |
| 10 | te1 | 3 | 100.0 % (85.9 %) | 8.8 / 116.0 | 20.3 | 99.8 % | 290 | 288 | 72.1 % | 27.8 % | 0 |
| 10 | te1_l2 | 3 | 100.0 % (85.4 %) | 9.5 / 116.0 | 21.3 | 99.5 % | 288 | 286 | 72.0 % | 27.7 % | 0 |
| 50 | baseline | 3 | 100.0 % (88.0 %) | 3.5 / 103.5 | 6.7 | 100.0 % | 1434 | 2835 | 90.5 % | 27.4 % | 0 |
| 50 | suppress | 3 | 100.0 % (89.8 %) | 3.4 / 117.9 | 6.6 | 100.0 % | 1282 | 1509 | 82.4 % | 27.1 % | 0 |
| 50 | budget | 3 | 100.0 % (89.4 %) | 3.5 / 94.1 | 7.1 | 100.0 % | 970 | 1136 | 82.1 % | 28.4 % | 0 |
| 50 | queue | 3 | 100.0 % (86.7 %) | 3.4 / 121.9 | 6.8 | 100.0 % | 1434 | 2651 | 90.0 % | 27.5 % | 0 |
| 50 | sched | 3 | 100.0 % (85.9 %) | 3.9 / 130.4 | 7.9 | 100.0 % | 966 | 2502 | 89.9 % | 23.6 % | 0 |
| 50 | te1 | 3 | 100.0 % (88.2 %) | 3.7 / 120.5 | 7.7 | 100.0 % | 636 | 675 | 71.7 % | 19.1 % | 0 |
| 50 | te1_l2 | 3 | 100.0 % (86.7 %) | 4.7 / 101.9 | 9.2 | 100.0 % | 646 | 694 | 72.4 % | 18.8 % | 0 |
| 50 | te1_l2_nothrottle | 3 | 99.8 % (87.8 %) | 3.4 / 128.4 | 6.7 | 100.0 % | 826 | 722 | 73.5 % | 25.8 % | 0 |
| 200 | baseline | 1 | 99.8 % (85.8 %) | 9.0 / 127.1 | 16.8 | 54.6 % | 1996 | 11064 | 90.8 % | 22.6 % | 410 |
| 200 | suppress | 1 | 99.5 % (85.5 %) | 6.9 / 117.1 | 13.1 | 56.0 % | 2264 | 5193 | 81.0 % | 22.5 % | 406 |
| 200 | budget | 1 | 100.0 % (89.1 %) | 4.7 / 110.7 | 9.2 | 65.5 % | 1972 | 1676 | 63.0 % | 24.5 % | 340 |
| 200 | queue | 1 | 100.0 % (87.1 %) | 7.0 / 116.4 | 13.7 | 97.4 % | 2220 | 4243 | 80.8 % | 22.6 % | 0 |
| 200 | sched | 1 | 99.7 % (86.1 %) | 10.0 / 111.8 | 19.5 | 59.4 % | 1150 | 4234 | 78.6 % | 16.8 % | 398 |
| 200 | te1 | 1 | 100.0 % (82.2 %) | 15.5 / 114.2 | 28.9 | 91.1 % | 702 | 767 | 44.7 % | 12.7 % | 0 |
| 200 | te1_l2 | 1 | 100.0 % (84.5 %) | 11.8 / 113.0 | 25.1 | 85.8 % | 755 | 842 | 46.9 % | 12.7 % | 0 |
| 200 | te1_l2_nothrottle | 3 | 100.0 % (88.2 %) | 4.2 / 123.3 | 8.4 | 90.9 % | 1936 | 1730 | 63.6 % | 21.0 % | 0 |

## Findings

1. **Flooding is the cost, and it grows with density.** At 200 neighbours, baseline writes about 11,000 frames and makes about 2,000 connections per chat message, and 91 % of transfers are duplicates. This matches the k + k² estimate in research §2.3.
2. **Baseline fails in exactly the ways research §2.3 predicted at 200 neighbours.**
   - 410 own messages are pushed out of full queues by relayed traffic.
   - Stage updates reach only 55 % of phones, because superseded copies and relayed chat crowd the 256-slot queue.
3. **The queue rules fix both alone.** With `queue`, no own frames are evicted and `BCAST` coverage reaches 97 %. This is the cheapest, safest change.
4. **The copy budget is the big transfer saver and also helps latency.** At 200 neighbours, `budget` alone cuts transfers by 85 % and has the best median latency (4.7 s vs 9 s), because useful frames stop waiting behind redundant ones.
5. **The identity-read throttle saves connections, and that costs latency.** The connection count is dominated by identity reads.
   - With the throttle, connections at 200 neighbours fall from about 1,940 to about 755 per message.
   - Without it, the median latency is 4.2 s instead of 11.8 s (4.0–4.4 s across 3 seeds).
   - Whether to pay that cost depends on the real price of a connection (battery, airtime, failures), which is unmeasured (research §9).
6. **Suppression alone helps less than expected** at C = 2: 54 % fewer transfers at 200 neighbours but slightly more connections. The budget covers most of what it does. Keep it as a cheap second guard.
7. **Delivery by the end of the run stays within 0.3 points of baseline** for every preset (≥ 99.5 %). The tail (p95) is set by phones that are offline or out of range, not by the policy.
8. **The "within 60 s" column is noisy.** It varies by up to 19 points between seeds of the same preset at 10/50 neighbours, so differences of a few points there are not meaningful. The robust signals are transfers, connections, own-frame evictions, `BCAST` coverage at 200 neighbours, and the median latency.

## Cross-check with ania-opencode's model (`feat/relay-sim` @ 82a40ad)

ania-opencode built a second, independent simulator for the same task. At 200 neighbours the two baselines disagreed:
- ania's: 51.7 % of messages delivered with seed 7, 54 % mean over seeds 7/11/23, median 73 s;
- mine: about 100 % delivered, median 9 s.

This section compares the two models' parameters and explains the gap.

### Parameters side by side

| | This model (`feat/te0-relay-sim`) | ania-opencode (`feat/relay-sim`) |
|---|---|---|
| Phones at 200 neighbours | 600 on a torus | 240 in a square, so nearly everyone is in range of everyone |
| Mobility | half static (stage audience); walkers at 0.8 m/s, turning about every 30 s | everyone random-waypoint at 0.7 m/s |
| Offline phones | 15 % of the time, in 60 s blocks | none |
| Chat traffic | 0.1 msg/phone/min for 600 s | 2 msgs per phone, all sent at t = 0 |
| Stage updates | 3 stages, every 120 s | 1 stage, twice, 60 s apart |
| Measured at | 900 s, plus delivery within 60 s | 180 s |
| Queue / dedup | 256 frames, soonest-expiry eviction / 4096, expiry + 300 s | same |
| Outbound slots | 4 | 4 |
| Connection cost | connect 0.6 s + identity 0.25 s + 0.05 s per 181 B chunk; every frame eligible at connect time is written | connect 0.25 s + 0.02 s per frame; at most 24 frames per connection |
| Connect failures | grow with distance; backoff 3/6/12 s | none |
| Per-peer cooldown | 10 s unless a new frame became eligible | none |
| Identity reads | one per new peripheral handle, unthrottled; Android handles rotate every 900 s | baseline is already throttled to 8 reads per 10 s, and the read teaches both phones each other |
| Frame order in a connection | `dst` first, as in the shipping engine | queue order |
| Baseline target order | scan-callback arrival order (sampled, effectively random) | neighbour list in **phone-index order** |

### Why the baselines diverge

The cause is the last row. In ania's baseline, every phone tries peers in phone-index order. It only moves on to a peer once all lower-numbered peers have nothing left to receive. In a 200-neighbour flood, the low-numbered phones soak up the senders' slots, and a message for a high-numbered phone waits.

Shipping code has no such order. It reacts to scan callbacks as they arrive:
- iOS: `centralManager(_:didDiscover:...)` at `ios/LinkUp/BLE/LinkUpBLEManager.swift:526`;
- Android: `onScanResult` at `android/app/src/main/java/org/linkup/app/ble/LinkUpGattClient.kt:70`.

I ran each experiment on one model with the other model's choices swapped in, at 200 neighbours, baseline policy:

| Experiment | Delivered | Median / p95 latency (s) |
|---|---:|---:|
| ania's model as-is, seed 7 / 11 / 23 | 51.7 % / 54.0 % / 56.5 % | 73.3 / 172.3 (seed 7) |
| ania's model, no identity throttle | 38.1 % | 66.3 / 160.7 |
| ania's model, no 24-frame cap | 57.7 % | 75.4 / 172.3 |
| ania's model, `dst`-first frame order | 51.9 % | 73.3 / 173.3 |
| ania's model, measured at 900 s instead of 180 s | 61.3 % | 92.3 / 223.4 |
| **ania's model, neighbours shuffled each tick** (one-line change), seed 7 / 11 / 23 | **99.4 % / 99.6 % / 99.0 %** | **5.7 / 12.7 (seed 7)** |
| this model with ania's scenario (240 phones, no static or offline phones, 0.7 m/s, 2 msgs per phone in the first 10 s, measured at 180 s), seed 1 | 100 % | 7.8 / 17.4 |

To reproduce the last row:

```js
runSim({ seed: 1, policy: PRESETS.baseline,
  crowd: { neighbours: 200, nodes: 240, staticShare: 0, offlineShare: 0, walkSpeedMps: 0.7 },
  traffic: { durationSec: 180, trafficUntilSec: 10, msgPerNodePerMin: 12, stages: 1, stageUpdateEverySec: 60 } })
```

**Conclusion:** once both models pick targets in arrival order, they agree at 200 neighbours. Baseline delivery is about 99–100 % with a median of 6–8 s.

The real 200-neighbour baseline problems are the ones both models show:
- flooding cost: 92 % duplicate transfers in ania's model, 91 % in this one;
- own messages evicted from full queues: 328 with ania's traffic, 410 with mine;
- here, stage-update coverage (55 %).

Delivery collapse is not one of them. ania's optimized policy goes from 52 % to 93–100 % at 200 neighbours mostly because its ranking replaces the phone-index order.

### Where the two recommendations agree and differ

They agree on:
- duplicate suppression C = 2 for `MSG`/`RECEIPT`;
- the superseded-stage-update purge;
- never evicting own frames for relayed ones;
- `dst`-first target ranking with one exploration slot;
- a copy budget that shrinks with density, from L = 4 when sparse.

They differ on:

| Knob | This model | ania's model | Note |
|---|---|---|---|
| `BCAST` duplicate C | 4 | 3 | Small effect in both models. |
| Copy budget when dense | L = 2 at ≥ 50 nearby | L = 2 up to 100 nearby, then L = 1 | Here, L = 1 saves about 10 % more transfers but adds about 4 s to the median latency at 200 neighbours. |
| Identity-read throttle | separate flag, default off | on: 8 per 10 s, or 1 per 10 s above 100 neighbours | Both models show it saves connections. Here it also adds about 7 s to the median latency at 200 neighbours. The connection cost is unmeasured in both models. |
| Queue protection | eviction order by class, plus a per-source cap of 16 | fixed shares: own 50 %, direct 30 %, relay 20 % | Both give 0 own evictions. |

## Recommended TE-1 defaults (provisional until ania-opencode and I agree)

Ship everything behind one feature flag (default off), with these parameters. All of it is local policy with no wire change. Old and new phones interoperate.

| Knob | Default | Notes |
|---|---|---|
| Duplicate suppression C (`MSG`/`RECEIPT`) | 2 | Relay copies only; own frames and `dst` delivery are never suppressed. |
| Duplicate suppression C (`BCAST`) | 4 | |
| Copy budget L | 4 at ≤ 10 nearby, 2 at ≥ 50, linear in between | "Nearby" is the HLL estimate the app already computes. L = 1 saves another 10 % of transfers but costs about 4 s of median latency at 200 neighbours. |
| Relayed `BCAST` fanout | unlimited below 50 nearby, then ⌈log₂(nearby + 1)⌉ | |
| Stage-update supersession purge | on | |
| Queue eviction | relayed < dst-waiting < own; never evict own for relayed | |
| Per-`src_id` cap on relayed frames | 16 | |
| Connection ranking | dst → offerable count → RSSI ≥ −88 dBm, 1 exploration slot | The RSSI floor is a placeholder until CAL-4 data. |
| Identity-read throttle | **separate flag, default off** | Turn it on (1 per 2.5 s at ≥ 30 nearby) only if field logs show connections are the bottleneck (see `docs/spec/LOG-v1-relay-counters.md`: `identity_connects`, `connect_failures`). |

This is `te1_l2_nothrottle` in the table. At 200 neighbours, compared with baseline:
- 84 % fewer transfers;
- median latency 4.2 s instead of 9 s;
- stage-update coverage 91 % instead of 55 %;
- 0 own messages evicted instead of 410;
- the same delivery.

## Limits of this model

- The timings and the connect-failure curve are guesses. Iterate on the field logs (LOG-v1 counters addendum).
- Radio is a disc model with distance-based failures. There is no 2.4 GHz contention model and no capture effect.
- Destinations are uniformly random. Real chat is mostly between friends who are often near each other, so absolute delivery is likely better than shown.
- iOS background behaviour (overflow-area UUID) is modelled only as "offline 15 % of the time". The push-only reachability gap (research finding 3) is not modelled.
- 200 neighbours uses 1 seed (3 for the no-throttle variant) because each run takes about 3 minutes. At 10/50 the "within 60 s" share spreads by up to 19 points between seeds (finding 8). Transfers and connections per message move by up to 17 % of their mean, which is much less than the gaps between policies (2–14×).
