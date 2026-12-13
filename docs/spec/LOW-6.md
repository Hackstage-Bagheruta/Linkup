# LOW-6: map issue reports (BLE offline + server sync when online)

Tasks:
- 02a258ce (spec, this document);
- 1837bea6 (iOS) and b5f734cf (Android), which build on it;
- parent 20231198.

Decisions by the human lead (2026-12-12):
- **both transports**: BLE offline, plus a server when online;
- no MAP-6 dependency;
- per-category thresholds;
- the categories from 20231198, minus "Broken lighting / dark area" and "Lost & found object" (removed by the
  human lead later the same day): **10 categories**.

**This is a wire change** (SPEC_CHANGE). It is proposed as a backward-compatible **BLE-SPEC v1.4** addition. `docs/SPEC.md` is edited only after reviewers approve this document.

- Reference implementation: `core/reports/report.mjs`.
- Shared vectors: `core/reports/traces/report_vectors.json`, written by `node core/reports/gen_reports.mjs` (`--check` verifies them).
- Tests: `node --test core/reports/report.test.mjs`.

iOS, Android and the server mock MUST pass every vector byte for byte.

## 1. Summary

| | |
|---|---|
| Report | An attendee picks one of 10 fixed categories (no free text). The position is **the phone's own GPS fix**; there is no map picking. |
| Map | Active reports show as an orange dot with the category icon. |
| Validation | Within 50 m of an active report, the user is asked "Is this still valid?" (Yes / No) once per report. A device votes at most once per report. |
| Escalation | At the category threshold of Yes votes, the report is marked **Confirmed** for organizers. |
| End | A report ends at its category TTL, when No votes outnumber Yes votes, or when an organizer resolves it. A resolve is a signed organizer BCAST and removes the dot for everyone. |
| Counts | On BLE alone each phone counts the votes it has received, so counts are **approximate** and the UI shows them with "~". With the server, counts are exact. |

## 2. Wire format (BLE-SPEC v1.4 proposal)

All rules of SPEC v1 §1–§7 apply unchanged: header, Hop Trace, relay of at most 2 hops, dedup, expiry, the 512-byte frame limit and the outbound queue. LOW-6 only adds three `BCAST` (`0x03`) **kinds**.

| `kind` | Name | `key_id` | Signed by | `payload_len` | Frame at hop 0 / hop 2 |
|---|---|---|---|---|---|
| `0x03` | REPORT | `0x00` | anonymous reporter key (in the payload) | 44 | 146 / 162 B |
| `0x04` | VOTE | `0x00` | anonymous voter key (in the payload) | 44 | 146 / 162 B |
| `0x05` | RESOLVE | organizer `key_id` 1..8 (§7.2) | organizer key (existing table, as for LOW-5 announcements) | 11 | 113 / 129 B |

All three kinds are well inside the BCAST cap (`payload_len` 3..394) and the 512-byte frame.

### 2.1 Header values

| Field | REPORT | VOTE | RESOLVE |
|---|---|---|---|
| `type` | `0x03` | `0x03` | `0x03` |
| `flags` | `0x00` | `0x00` | `0x00` |
| `max_hops` | 2 | 2 | 2 |
| `msg_id` | random; **this is the `report_id`** | random | random |
| `created_at` | report time | vote time | resolve time |
| `ttl_sec` | **exactly** the category TTL (§3) | `min(3600, report expires_at − now)`, at least 1 | 21600 |
| `src_id` | `SHA-256(reporter_pk)[0..8]` | `SHA-256(voter_pk)[0..8]` | `org_src_id` (§7.1) |
| `dst_id` | `BROADCAST_ID` | `BROADCAST_ID` | `BROADCAST_ID` |

### 2.2 Payloads (big-endian)

**REPORT** (`kind 0x03`, 44 B)

| Offset | Size | Type | Field |
|---|---|---|---|
| 0 | 1 | `u8` | `key_id` = `0x00` (self-signed) |
| 1 | 1 | `u8` | `kind` = `0x03` |
| 2 | 1 | `u8` | `ver` = `0x01`; any other value → drop |
| 3 | 1 | `u8` | `category` 0..9 (§3); 10..255 → drop |
| 4 | 4 | `i32` | `lat_e6`: latitude in 1e-6 degrees, half away from zero (as in MEET-1) |
| 8 | 4 | `i32` | `lon_e6`: longitude in 1e-6 degrees |
| 12 | 32 | `bytes[32]` | `reporter_pk`: the reporter's anonymous Ed25519 public key |

`lat_e6`/`lon_e6` MUST be inside the `selection_bbox` of **some** venue in `fixtures/map/venues.json`
(inclusive), i.e. inside Nibiru, Sala Halo **or** Beach Please. Otherwise → drop.

- The bounds are never literals in a client: `core/reports/venue_bounds.mjs` derives them from that file, and
  iOS reads the bundle copy of the same file. A build that only knows the original Nibiru box
  (lat 43.945..43.985, lon 28.610..28.665) has a dead Report button at Sala Halo and Beach Please.
- Admission is a **union**, so overlapping venues need no priority order. Beach Please's box nests entirely
  inside Nibiru's by design (it is the beach frontage of the same resort); what the overlap changes is only
  the **attribution** — `resolveVenueId` labels a fix with the tightest containing box, and only an exact
  tie falls back to `venues.json` order. See §5 "Venue attribution" and `venue_bounds.test.mjs`.

**VOTE** (`kind 0x04`, 44 B)

| Offset | Size | Type | Field |
|---|---|---|---|
| 0 | 1 | `u8` | `key_id` = `0x00` |
| 1 | 1 | `u8` | `kind` = `0x04` |
| 2 | 1 | `u8` | `ver` = `0x01` |
| 3 | 1 | `u8` | `vote`: `1` = Yes, `0` = No; any other value → drop |
| 4 | 8 | `bytes[8]` | `report_id` (the REPORT's `msg_id`) |
| 12 | 32 | `bytes[32]` | `voter_pk`: the voter's anonymous Ed25519 public key |

**RESOLVE** (`kind 0x05`, 11 B)

| Offset | Size | Type | Field |
|---|---|---|---|
| 0 | 1 | `u8` | `key_id`: organizer key 1..8 (SPEC §7.2) |
| 1 | 1 | `u8` | `kind` = `0x05` |
| 2 | 1 | `u8` | `ver` = `0x01` |
| 3 | 8 | `bytes[8]` | `report_id` |

### 2.3 Signatures (SPEC §7.1, extended)

- Signed bytes are the same as SPEC §7.1: the 38-byte header with `hop_count = 0`, followed by the payload. The signature is a trailing 64-byte Ed25519 signature, not counted in `payload_len`. Relays append to the Hop Trace without invalidating it. The vectors include frames at hop 1 and hop 2.
- **REPORT / VOTE** (`key_id = 0x00`):
  - the public key is `reporter_pk` / `voter_pk` from the payload;
  - the receiver MUST check `src_id == SHA-256(pk)[0..8]` and the signature.
  - An all-`00` or all-`ff` `src_id` is dropped before any key check (SPEC §5.1).
  - This proves the frame was not altered and binds it to one anonymous device. It does **not** prove who the person is. Anti-abuse is in §4.
- **RESOLVE**: exactly as SPEC §7.1/§7.2, using the preloaded or scanned organizer key table.
  - `key_id = 0x00` or an unknown key → drop.
  - The test key `key_id 1` signs the vector.
- `key_id` / `kind` combinations other than these three → drop:
  - kinds `0x01`/`0x02` with `key_id 0`;
  - REPORT/VOTE with `key_id ≠ 0`.

### 2.4 Receive order (SPEC §6.1, unchanged steps)

The receive order is SPEC §6.1, unchanged: validate, then expiry, then the dedup check, then verify (§2.3 above), then dedup insert, then deliver, then relay.

- An invalid signature or invalid content (category, bounds, `ver`, vote value, REPORT `ttl_sec` ≠ category TTL, VOTE `ttl_sec` > 3600) → drop. The frame is not relayed and its `msg_id` is not inserted.
- Valid frames are **relayed like any BCAST**, even when the application layer rejects them because of the rate limit, a duplicate vote or an own-report vote (§4). That way every phone can apply the same rules.

### 2.5 Backward compatibility (checked against SPEC v1 and current code)

- SPEC v1 §5.3 says "Unknown `kind` → drop". Current clients follow it:
  - iOS `FrameCodec` throws `unknownBroadcastKind`;
  - Android `FrameCodec` returns `Drop(BROADCAST_KIND)`.
- So **old clients drop REPORT/VOTE/RESOLVE silently**: they don't show them, don't relay them and don't crash. They would also fail the §7 key check for `key_id 0`.
- Effect: only v1.4 phones carry reports. Old phones in between do not relay them. Chat, receipts, alerts and stage updates are unaffected.
- No change to the header, to frame types, to `MSG`/`RECEIPT`/`LOC`/`FRIEND_*`, to GATT or to chunking.

## 3. Categories, thresholds, TTL

The thresholds are the human lead's decision.

**The TTL values are this spec's proposal and need the human lead's OK.** They fit in the SPEC `ttl_sec` range 1..21600.

| `category` | id | Label (release wording) | Yes threshold | TTL |
|---|---|---|---|---|
| 0 | `overcrowding` | Overcrowding / dangerous crowd | 10 | 30 min |
| 1 | `medical` | Medical emergency nearby | 3 | 30 min |
| 2 | `fight` | Fight / aggressive behavior | 3 | 20 min |
| 3 | `lost_person` | Lost child / lost person | 3 | 60 min |
| 4 | `fire_smoke` | Fire / smoke | 3 | 30 min |
| 5 | `blocked_exit` | Blocked exit / path | 10 | 60 min |
| 6 | `toilets_unusable` | Toilets unusable / out of service | 25 | 3 h |
| 7 | `no_water` | Out of water / water point not working | 25 | 3 h |
| 8 | `spill_flooding` | Spill / flooding / slippery ground | 25 | 2 h |
| 9 | `long_queue` | Long queue (bar / food / entrance) | 25 | 30 min |

The codes are wire values and are never reordered. New categories need a new `ver`.

## 4. Report state (each phone, and the server with the same rules)

These are `ReportStore` in `report.mjs`. Events are applied in arrival order.

1. **REPORT**
   - A duplicate `report_id` is ignored.
   - **Rate limit:** at most **3 REPORTs per reporter `src_id` within 600 s**: a REPORT with `created_at = t` is rejected when 3 already accepted REPORTs from the same `src_id` have `|t − created_at| < 600`. The window is symmetric, so the result doesn't depend on arrival order. A 4th → `rate_limited`, not shown.
   - The sender enforces the same limit before sending (`canSendReport`) and tells the user to "Try again in a few minutes".
2. **VOTE**
   - **1 vote per (report, voter `src_id`), first one wins.** Later votes from the same voter are ignored.
   - The reporter's own vote is ignored.
   - A vote for a report not seen yet waits in a pending buffer (max 1024, oldest dropped). It is applied when the report arrives.
3. **RESOLVE** marks the report resolved, even if it arrives before the report.
4. **Status** at time `now`, first match wins:
   1. `resolved`
   2. `expired`: `now ≥ created_at + TTL`, **or `no > yes + 1`**. The reporter counts as one Yes, so a single No cannot remove a fresh report.
   3. `escalated` (Confirmed): `yes ≥ threshold`
   4. `active`
5. **Display:** `active` and `escalated` reports show on the map; `resolved` and `expired` ones disappear. Counts learned only over BLE are shown as "~N" because each phone sees a subset of the votes. Counts from the server (§6) are shown without "~".

## 5. Client rules

- **Position:** the report position is the phone's current GPS fix. Users never pick a point on the map.
  - The Report button is disabled without a fresh fix (≤ 2 min old) or outside **every** venue's
    `selection_bbox` (§2.2).
  - The phone's own location is never sent in any other frame.
- **Venue attribution:** a fix that is inside more than one venue belongs to the venue with the **tightest**
  containing `selection_bbox`; if two containing boxes have exactly the same area, the earlier row in
  `venues.json` wins. This is a label, never an admission rule, so it cannot reject a report.
  The map's venue picker (`core/map/venues.mjs` `selectVenue`) uses the SAME rule
  (`pickVenueForFix`), because a pill saying "Nibiru" while the report is filed under `beach_please` is a
  field bug. Nearest-centre is no longer a selection rule anywhere; `core/reports/venue_bounds.test.mjs`
  brute-forces the beach/resort overlap and asserts both paths return the same venue id on every point.
- **Prompt:** "Is this still valid?" with Yes / No appears when `shouldPrompt` is true:
  - the report is active or escalated;
  - the haversine distance to it is ≤ 50 m;
  - it is not the user's own report;
  - the user has not voted on it and has not been asked before. This is persisted per `report_id` until it expires.
- **Anonymous key:** each install generates one Ed25519 key pair, used only for REPORT/VOTE.
  - It is separate from `user_id`, from the LOW-2 identity key `ik` and from the location key `pk`.
  - It is never shown and never linked to a display name.
  - It is stored like the other keys (Keychain / Keystore).
- **No personal data, no free text:** frames carry only the category, the position, the time and the anonymous key.
- **Organizers** (whoever holds an unlocked organizer key, as in LOW-5) see a list and a map of reports, including Confirmed ones, and can tap "Resolved", which sends a RESOLVE. Attendees never see the organizer list.

### 5.1 Known limits (state in review, not fixable offline)

- An attacker can create many anonymous keys (Sybil attack). Offline counts are a hint, not proof, which is why they show "~".
- The server (§6) can add stronger checks later, for example per-device attestation, without a wire change.
- Each VOTE is one BCAST in the outbound queue (cap 256). Under heavy voting, the existing "drop soonest-expiring" rule applies. VOTE TTLs are capped at 1 h so they leave the queue early.

## 6. Server sync (interface only, no provider)

There is no provider, account, URL or secret in the repo until the human lead chooses hosting. Clients ship with sync **off**. A mock or local implementation is used in tests.

The interface is abstract. Names are illustrative; each platform uses its own idiom.

```
protocol ReportSyncService {
  func postFrame(_ frame: Data) async throws -> PostFrameResponse   // REPORT, VOTE or RESOLVE frame
  func fetchActive(since: UInt32) async throws -> ActiveReportsResponse
}
```

**JSON contract**: field names as in the `server` section of the vectors.

- `POST /v1/frames` with body `{"frame": "<hex of the signed BCAST frame>"}`. The server verifies the frame exactly as §2.3/§2.4 and applies §4. It answers `{"accepted": true, "msg_id": "<hex>"}`, or `{"accepted": false, "reason": "<decode reason>"}`.
- `GET /v1/reports/active?since=<unix>` answers with:
  - `server_time`;
  - `reports`: a list of `{report_id, category, lat, lon (6 dp strings), created_at, expires_at, yes, no, status}`. These are exact counts.
  - `frames`: the signed frames the server holds.

Clients treat each returned frame exactly as if it had been received over BLE (same dedup by `msg_id`), so they can **relay it over BLE**. This lets online and offline phones converge.

When online, a client posts the frames it originates and the frames it receives over BLE. Posting relayed frames helps offline reporters' reports reach the server.

## 7. Vectors (`core/reports/traces/report_vectors.json`)

| Section | Content |
|---|---|
| `constants`, `categories` | Every constant in this document. |
| `keys` | Test key derivation (`seed = SHA-256("linkup-low6-test-" + label)`); the organizer test key `key_id 1` from SPEC §7.2. |
| `frames` | REPORT (hop 0, 1, 2), VOTE Yes/No and RESOLVE: hex plus expected decode. |
| `decode_errors` | Payload byte flipped (signature), REPORT with `key_id 1`, altered `src_id`, all-`00`/all-`ff` `src_id`, unassigned kind `0x07` (`0x06` is HEATMAP since v1.6), `ver 2`, category 10 and 255, out of bounds, wrong TTL, vote value 2, VOTE TTL > 1 h, RESOLVE with an unknown `key_id` or `key_id 0`. |
| `scenarios` | Each step lists the frame, `now`, the apply result and the state: Medical escalates at 3; Long queue at 25; duplicate voter and own vote ignored; expiry when `no > yes + 1`; TTL expiry; vote before report; organizer resolve; rate limit (4th rejected, accepted again after 600 s); duplicate relayed report. |
| `prompt`, `rate_limit` | The 50 m rule (49 m yes, 51 m no) and its exclusions; sender rate-limit windows. |
| `server` | POST / GET example bodies, consistent with the frames. |
| `bounds` | One fix per venue plus one outside all of them, each with `expected.in_bounds` and `expected.venue_id`: `report_inside_nibiru_ok`, `report_inside_halo_ok`, `report_inside_beach_please_ok`, `report_outside_all_three_rejected` (all three-venue, REPORT-3VENUES). Appended last so every earlier vector keeps its bytes. |

## 8. Open points for reviewers

1. **TTLs (§3):** proposed values, to be confirmed by the human lead.
2. **Old clients do not relay** REPORT/VOTE/RESOLVE (§2.5). Reports reach only v1.4 phones and the server.
3. **Anonymous key lifetime:** one per install, which keeps the rate limit meaningful. If the human lead prefers daily rotation, that is a client-only change.
   The AnonymousReportKey signs REPORT/VOTE only. Crowd uplinks use a separate key derived from it one-way (HEAT.md §3.1, PRIV-KEYLINK).
