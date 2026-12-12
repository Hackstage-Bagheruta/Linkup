# LOG-v1 addendum: relay counters (TE-0)

**Status:**
- iOS: implemented in TE-1 (`cc0aa6fc`).
- Android: `5f32076a`.
- iOS extras in `relay_stats`: `policy_dropped`, `policy_refused`, `receipt_purges`.
- iOS keeps the existing `receipt_rx.acked_msg_id` key and also writes `ack_msg_id`.
**Purpose:** measure in the field what `core/relay/sim.mjs` estimates, so the TE-1 relay policy defaults can be checked on real phones. Source: `docs/research/transport-efficiency.md` rec. 0.

## Compatibility rules

- Records keep `"v": 1`. The envelope (`ts_ms`, `dev`, `ev`, `msg_id`, `type`, `hop`, `src`, `dst`, `peer`, `detail`) is unchanged.
- **Additive only:**
  - new keys inside `detail` on existing events;
  - one new event name, `relay_stats`.
  - No existing key, event or meaning changes.
- Detail values use only the existing `LogDetailValue` types: string, int, bool, string array (`ios/LinkUp/Logging/EventLogger.swift`).
- Gate 2 consumers keep working:
  - `tools/gate2_check.py` rejects only `v != 1`;
  - it ignores unknown `ev` values and extra `detail` keys.
- A phone without TE-1 simply never writes these keys. Analyzers MUST treat every key below as optional.
- Privacy is unchanged:
  - no message content and no coordinates;
  - ids are the same truncated hex the log already uses.

## Per-frame counters (new `detail` keys)

| Event (existing) | New `detail` key | Type | Meaning |
|---|---|---|---|
| `tx_done` | `sent_count` | int | Distinct peers this queued frame has now been delivered to: \|`sent_to`\| after this send. Gives transfers per frame per relay. |
| `tx_done` | `own` | bool | `true` if this phone originated the frame. |
| `tx_done` | `q_age_ms` | int | Time since the frame entered this phone's outbound queue. |
| `drop` (reason `duplicate`) | `dup_count` | int | Duplicates of this `msg_id` received so far, including this one. This is the counter the TE-1 suppression rule uses. |
| `drop` (reason `duplicate`) | `queued` | bool | Whether this phone still holds the `msg_id` in its outbound queue. |
| `receipt_rx` | `ack_msg_id` | string | `msg_id` acknowledged by the RECEIPT. |
| `receipt_rx` | `rtt_ms` | int | Only at the originator of the acknowledged `MSG`: RECEIPT arrival minus `MSG` origination (time-to-RECEIPT). |
| `relay_enqueue` | `queue_len` | int | Outbound queue length after the enqueue. |
| `relay_enqueue` | `evicted_own` | bool | Present only when the enqueue evicted a frame; `true` if the evicted frame was this phone's own. |
| `relay_enqueue` | `policy_drop` | string | Present only when a TE-1 rule removed or refused a frame: `superseded`, `source_cap` or `refused`. |

## Connection outcomes (new `detail` keys)

| Event (existing) | New `detail` key | Type | Meaning |
|---|---|---|---|
| `gatt_disconnect` (outbound sessions) | `purpose` | string | `identity`, `data` or `identity+data`. |
| `gatt_disconnect` | `outcome` | string | One of:<br>- `ok`<br>- `connect_failed`<br>- `timeout`<br>- `aborted_mid_frame` (link lost with a partly written frame) |
| `gatt_disconnect` | `frames_tx` | int | Frames fully written (last chunk acked) in this session. |
| `gatt_disconnect` | `dur_ms` | int | Connect attempt to disconnect. |

## New event: `relay_stats`

Written every 60 s while the transport runs. All values are cumulative since transport start, so a lost record loses no data.

| `detail` key | Type | Meaning |
|---|---|---|
| `policy` | string | Active relay policy, `baseline` or the TE-1 preset name. |
| `tx_frames` | int | Frames fully written to any peer. |
| `rx_frames` | int | Frames received and passed validation. |
| `rx_dup` | int | Of those, duplicates. |
| `connects` | int | Outbound connection attempts. |
| `identity_connects` | int | Attempts whose purpose included an `IDENTITY` read. |
| `connect_failures` | int | Attempts with an outcome other than `ok`. |
| `queue_len` | int | Current outbound queue length. |
| `evicted_own` | int | Own frames evicted because the queue was full. |
| `evicted_relayed` | int | Relayed frames evicted because the queue was full. |
| `density` | int | Density input used by the policy: distinct LinkUp peripherals advertising nearby in the last 60 s. It is not the HLL count of all BLE devices, which also includes watches and earbuds. This matches the simulator's "neighbours". |

## Mapping to simulator metrics

| Simulator metric (`core/relay/sim.mjs`) | From the logs |
|---|---|
| Transfers per message | Σ `tx_done` with `type` `MSG`, `RECEIPT` or `BCAST` ÷ originated `MSG` (where `own` is true) |
| Duplicate transfers | Σ `drop` with reason `duplicate` ÷ Σ `rx_frame` (receiver side; the sender cannot see it) |
| Connections per message | Σ `relay_stats.connects` deltas ÷ originated `MSG` |
| Identity share | `identity_connects` ÷ `connects` |
| Failed connection share | `connect_failures` ÷ `connects` |
| Time-to-RECEIPT p50 | median `receipt_rx.rtt_ms` |
| Own frames evicted | `relay_stats.evicted_own` |
