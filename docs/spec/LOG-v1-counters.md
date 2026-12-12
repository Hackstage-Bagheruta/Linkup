# LOG-v1 counter addendum (TE-0 / TE-1)

Status: **spec only**. Platform logging lands with TE-1 (`cc0aa6fc` iOS, `5f32076a` Android).
No wire change and no new payload content.

## 1. Why

`docs/research/transport-efficiency.md` recommendation 0 needs per-frame numbers before TE-1 tunes
relay policy: transfers, duplicate receptions, time-to-RECEIPT and connection outcomes. `LOG-v1` is
already the JSONL evidence format used by `tools/gate2_check.py` and exported from Radar → Logs.
This addendum adds **optional flat fields** to existing records. Old readers ignore unknown keys;
old writers simply omit them. Nothing about the existing 12 fixed keys changes.

## 2. Optional fields

| Field | Type | On events | Meaning |
|---|---|---|---|
| `relay_tx` | u32 | `tx_frame`, `relay_enqueue`, `deliver`, `receipt_rx` | Total GATT hand-offs that offered this `msg_id` at this node. Monotonic per message while it is queued. |
| `dup_rx` | u32 | `rx_frame`, `drop`, `deliver`, `receipt_rx` | Duplicate receptions of this `msg_id` seen at this node (peer already had it). |
| `ttr_ms` | u32 | `deliver`, `receipt_rx` | Time from first local `tx_frame` of the `MSG` to the receipt/ack, milliseconds. Omitted when not known. |
| `hops` | u8 | `deliver`, `receipt_rx` | Hop count of the delivered frame (already derivable from `hop`/trace; kept for one-line analysis). |
| `copies_left` | u8 | `tx_frame`, `relay_enqueue` | Spray-and-wait budget remaining (TE-1). Omitted under baseline policy. |
| `conn_ms` | u32 | `tx_frame`, `rx_frame`, `gatt_disconnect` | Wall-clock duration of the GATT connection that carried the event. |
| `conn_result` | string | `gatt_disconnect`, `tx_frame` when it failed | `ok`, `timeout`, `gatt_133`, `gatt_147`, `gatt_19`, `stale_bond`, `peer_gone`, `cancelled`. |
| `identity_read` | bool | `tx_frame`/`rx_frame` of an identity-only connection | True when the connection existed only to read `IDENTITY`; no frame payload was transferred. |
| `policy` | string | any relay event | `baseline` or `optimized` (TE-1 flag). Lets one export compare both. |

Rules:
- Counters are per node and per `msg_id`; they reset when the message leaves the queue/dedup set.
- Emit at 100 % for relay events (they are small); never sample away a `deliver`/`receipt_rx`.
- `relay_tx`/`dup_rx` are cumulative for the life of the entry; consumers can compute per-connection
  deltas by grouping on `conn_ms`/`ts_ms`.
- `conn_result` and `conn_ms` are metadata only: no peer name, payload text, coordinates, keys or
  attachment bytes. Existing `msg_id`/peer-id privacy rules still apply (`SPEC.md §11`, LOW-1).

## 3. Derived metrics

From one or more phone exports:

| Metric | Derivation |
|---|---|
| delivery ratio | `deliver` for distinct `msg_id` / origin `tx_frame` with `hop == 0` |
| latency p50/p95 | `deliver.ts_ms − origin.tx_frame.ts_ms` over delivered `msg_id`s |
| GATT connections per delivered message | distinct `(conn_ms, ts_ms)`/`conn_result` records / delivered `msg_id`s |
| duplicate rate | `dup_rx` / (`relay_tx` + `dup_rx`) grouped by `msg_id` |
| identity-read share | `identity_read == true` connections / all connections |
| time-to-RECEIPT | `receipt_rx.ttr_ms` (or `deliver`/`receipt_rx` timestamps) |

## 4. Compatibility

- Keep `v: 1` and the existing field names. Do not rename or re-type existing keys.
- `tools/gate2_check.py` must not fail on the extra keys; add one fixture with all optional fields
  plus one without them.
- A missing field means "not measured", never zero. Do not synthesize it.
- The same addendum applies to the iOS `EventLogger` and the Android `LogV1` writer; the field names
  and enums above are shared verbatim.
