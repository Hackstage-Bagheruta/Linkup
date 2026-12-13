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

## New events: `pairing_ack_queued` and `pairing_ack_tx_path` (PAIR-ACK, `fe31fd99`)

Field bug: the iOS responder queued `FRIEND_ACK` for an initiator it had never `IDENTITY`-identified, so the
frame sat in the outbox until its 30 s TTL and the initiator never saw a 6-digit SAS. These two event names
(added to `LogEventName`, additive per the rules above) make the cause visible in the next field log.

| Event | `detail` key | Type | Meaning |
|---|---|---|---|
| `pairing_ack_queued` | `had_identified_link` | bool | An `IDENTITY`-identified peripheral for the initiator existed when the ACK was queued. `false` is the failing case. |
| `pairing_ack_queued` | `transport_running` | bool | The BLE transport was running (`start()` done). |
| `pairing_ack_queued` | `background_scan` | bool | Scan mode at that moment: background (service-filtered, low duty cycle) vs foreground. |
| `pairing_ack_queued` | `active_sessions` | int | Outbound GATT sessions in flight (`SPEC.md §3.3` cap is 4). |
| `pairing_ack_queued` | `free_slots` | int | `4 - active_sessions`: `0` means the ACK had to wait for a slot. |
| `pairing_ack_queued` | `window_s` | int | Delivery budget in seconds: the `FRIEND_ACK` TTL (`PairingEngine.friendAckTTLSec`). |
| `pairing_ack_tx_path` | `path` | string | Delivery path that carried the ACK: `same-link`, `pull`, or `identity-connect`. Only `identity-connect` exists in v1, because `SPEC.md §3` has no notify/indicate path ("the sender is always the central"). |
| `pairing_ack_tx_path` | `had_identified_link` | bool | Same flag as above, repeated on the delivery record. |
| `pairing_ack_tx_path` | `ms_since_req` | int | Milliseconds from queueing the ACK to the write response of its last chunk. |

Both events set `type` to `FRIEND_ACK`, `msg_id` to the ACK's `msg_id` and `peer` to the initiator's `user_id`.

### `pairing_ack_retry` (PAIR-ACK-STALE-BOND, `632ae482`)

Emitted when a connect is started to a peripheral that is still inside the 60 s stale-bond backoff (`CBError 14`)
because a **pairing** delivery is urgent for that peer (or, when the peripheral is not identified yet, for any
pairing peer). The RANGE carrier's urgent window never triggers it. `msg_id`/`type` are absent; `peer` is the
peer recorded at the stale-bond failure when known.

| `ev` | key | type | meaning |
|---|---|---|---|
| `pairing_ack_retry` | `reason` | string | Always `stale_bond` in v1. |
| `pairing_ack_retry` | `attempt` | int | Early retries on this peripheral since its last stale-bond failure was cleared. |
| `pairing_ack_retry` | `ms_since_failure` | int | Milliseconds since the stale-bond failure that started the backoff. |
An initiator that never receives the ACK leaves no `pairing_ack_tx_path` line: absence of that event next to a
`pairing_ack_queued` line is itself the signal.

## Find guidance events (UWB-GUIDED-TURN, DEBUG only)

Four additive event names behind `#if DEBUG`, written from the Find screen only. They exist because the field run
that motivated this work left no trace of the guidance at all: it was run against the UWB spike sheet, and its log
showed `uwb_sample` records with no `find_sessions`, no `find_uwb_used` and no `velocity_sample` — nothing to say
which screen had been tested. The rules above are unchanged: `"v": 1`, existing keys keep their meaning, Gate 2
ignores an `ev` it does not grade, and every key is optional for an analyzer.

| Event | `detail` key | Type | Meaning |
|---|---|---|---|
| `prompt_state_changed` | `state` | string | The observed walk state changed: `walking`, `turning` or `settled`. Written on change only. |
| `uwb_exchange` | `line` | string | DEBUG only. One RANGE token-exchange step (request sent/deferred, response sent/accepted, refused + reason), byte counts only — never the token or a peer id. ≤ 120 chars. |
| `turn_accumulated_deg` | `deg` | int | Rotation observed from the own-heading stream so far, whole degrees, positive = clockwise (≤ 1/s). Answers "did the turn reach 60°?" without asking the tester. |
| `arrow_obtained` | `bearing` | int | Compass bearing of the latched arrow, whole degrees. |
| `arrow_obtained` | `sigma` | int | The solver's own 1-sigma for that bearing, whole degrees. |
| `arrow_obtained` | `travel_cm` | int | The walker's PDR travel when the bearing was obtained, **centimetres** (same reason as `uwb_sample.distance_cm`: `LogDetailValue` has no double). |
| `arrow_invalidated` | `reason` | string | The latch rule that dropped the arrow: `peer_changed`, `distance_jumped`, `ttl_expired` or `travelled`. |
| `find_gate` | `refusal` | string | UWB-FIND-GATE-DIAG. One record per Find start attempt: `none` when the Nearby Interaction session started, otherwise the typed refusal — `flag_off`, `no_consent`, `ni_unavailable_os`, `ni_unavailable_state`, `ni_unavailable_hardware`, `no_exchange`, `cancelled`, `session_setup_failed`, `peer_token_refused`. |
| `find_gate` | `line` | string | The same verdict with the answers the gate read: `flag`/`consent`/`ni` (composite availability), `os`/`active`/`precise`/`dir` (`caps=unknown` when the adapter cannot itemise), `exchange=present/available`, `cancelled`, and a token-free `detail` (an exchange refusal name or the first failed reply check). ≤ 240 chars. |

None of them carries a coordinate or a peer identifier: the record's `peer` key stays null, as on every other event
in this file. `find_gate` exists because a field run recorded `find_sessions > 0` with `find_uwb_used = 0` and zero
`RANGE` frames: the start gate returned silently, so five different causes were indistinguishable off-device. It
carries no token, no hex id and no coordinate — asserted on the serialised line in `UWBFindGateTests`. `relay_stats` already carries `find_sessions` and `find_uwb_used`, so a run can be read for "was Find
even open?" without these four; they answer "what did the guidance do once it was?".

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
