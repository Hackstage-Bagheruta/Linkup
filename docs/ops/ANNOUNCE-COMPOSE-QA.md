# Announcement compose → publish → history → device read-back: QA walk

Task `qa/announce-compose`. Branch `qa/announce-compose`, based on `origin/main@62d3969`.

**Scope of this document:** an organizer creates an announcement on the desk UI, it appears in the
desk history with its real text, and a device token reads the same announcement back over
`GET /device/v1/announcements`. Everything below was run on this Fedora host against a **locally
booted copy of the repo's own organizer service** (`127.0.0.1:8788`) plus the repo's own desk UI
(`organizer-web/`, served statically on `127.0.0.1:8123`).

**No live write was performed.** Nothing in this walk touched CT118/CT120, `linkup.zuik.us.to`, or any
deployed database. The live-desk procedure in [§5](#5-operator-steps-for-the-live-desk-human-lead) is
for the human lead to run; §5.4 lists what would indicate the live desk is broken, and §6 lists what
this host cannot verify.

---

## 1. Verdict

| | Result |
|---|---|
| Organizer can sign in, compose (title, body, priority, audience), publish, see it in history, and have a device token read it back | **PASS** — 16/16 checks, `POST /org/v1/announcements` → `201`, device feed `200` |
| At `origin/main@62d3969` (before this branch) the **default** compose published an announcement that an iOS phone silently discards | **BUG, reproduced** — fixed here, regression test added |
| A cross-origin desk could not sign out, while telling the operator its token had been revoked | **BUG, reproduced** — fixed here, regression test added |
| A phone can verify a desk announcement **on a stock build** | **NOT PROVEN, and currently impossible**: both app trust stores (`android/app/src/main/assets/org_keys.json`, `ios/LinkUp/Resources/org_keys.json`) are `[]` on this branch as on main. See §6. |

One defect in the compose path was bigger than a cosmetic fix and is fixed here (§3). The wire format
is untouched: no header byte, payload byte, kind or length changed — only the *value* of the TTL that
the desk's own expiry choice implies.

---

## 2. The walk (after the fix)

Environment (all local, disposable):

```bash
export TMPDIR=$HOME/.cache/tmp
cd <worktree of qa/announce-compose>
# org service, own DB, own signing key, own bootstrap lead token
ORG_PORT=8788 ORG_HOST=127.0.0.1 ORG_DB_PATH=$TMPDIR/announce-qa/org-final.db \
ORG_SIGNING_SEED_HEX=1111…11 ORG_SIGNING_KEY_ID=1 \
ORG_DESK_TOKEN=qa-bootstrap-lead-token-please-change node server/org/server.mjs &
# the desk UI + its fixtures, from the repo root
python3 -m http.server 8123 --bind 127.0.0.1 &
# the desk provisions an organizer through its own route (role organizer, not lead)
curl -sS -o /dev/null -w '%{http_code}\n' -X POST http://127.0.0.1:8788/org/v1/users \
  -H 'authorization: Bearer qa-bootstrap-lead-token-please-change' -H 'content-type: application/json' \
  -d '{"username":"organizer-qa","password":"compose-flow-qa-2026","role":"organizer"}'
```

The desk was then driven in headless chromium (Playwright, out of tree) through
`http://127.0.0.1:8123/organizer-web/index.html?api=http://127.0.0.1:8788` — the documented
`?api=` dev/staging mode. Steps, HTTP codes and the rendered text:

| # | Step | Result | Evidence |
|---|---|---|---|
| 1a | Desk loads and resolves the API base | **PASS** | `#api-base` = `http://127.0.0.1:8788/org/v1` |
| 2a | Sign in as `organizer-qa` | **PASS** `200` | `POST /org/v1/session` → `200`, `{"token":"1ee0…","role":"organizer","key_id":1}` |
| 2b | Desk shows the organizer role | **PASS** | role chip = `organizer` |
| 3a | Compose title + body + priority + audience | **PASS** | counters `37 / 80 bytes`, `69 / 500 bytes`; audience = zones 3, 4; priority `Important` |
| 4a | Preview renders the payload, sends nothing | **PASS** | preview: title, body, `Priority: Important`, `Audience: Zones: Zone 3 - Main Arena Central Lawn, Zone 4 - Chill Tent`, `Payload size 69 / 500 body bytes` |
| 4b | Preview posts nothing | **PASS** | 0 `POST /announcements` before Send |
| 4c | Preview states the default 60-minute expiry | **PASS** | `Expires 05:52:14 UTC (60 min)` |
| 5a | Publish | **PASS** `201` | `POST /org/v1/announcements` → `201`; desk: *"Announcement sent. The server signed the frame (211 B); phones verify it like every broadcast."* |
| 5b | Response carries a signed frame | **PASS** | `frame_hex` 211 B, prefix `010300000200bac96eb7f0f5dbff6b1e247f0e`, `verify {ok:true,key_id:1}`, `id bac96eb7f0f5dbff` |
| 6a | History re-reads the frame (`ANNOUNCE-DESK-TEXT`) | **PASS** `200` | `title "Water point near Main Stage is closed"`, `body "Crew are refilling it now. Use the north water point in the meantime."`, `text`, `verify {ok:true,key_id:1}` |
| 6b | History row renders the real text | **PASS** | row: `Water point near Main Stage is closed` / body line / `Signed · Important · Zones: Zone 3, Zone 4 · 04:52:15 UTC` |
| 6c | History row shows the frame verdict, not a claim | **PASS** | `alert text frame, 211 B, key 1, hop 0, 3599 s TTL; … the server verified the frame against org_keys.json` |
| 6d | History survives the 5 s poll (server copy, not the tab's echo) | **PASS** | same row after `GET /org/v1/announcements` `200`, no `sent from this tab` marker |
| 7a | Second announcement, audience = everyone, 5-minute expiry | **PASS** `201` | `Main Stage running 10 minutes late`, frame 189 B, `300 s TTL` |
| 7b | Both announcements of the run listed | **PASS** | both rows present with their bodies and priorities `Routine` / `Important` |
| 8a | Sign out revokes the session | **PASS** `204` | `DELETE /org/v1/session` → `204` (before the fix: blocked, see §3.2) |
| — | Device read-back with a device token | **PASS** `201` + `200` | `POST /device/v1/enroll` → `201` (`token_kind: install_pubkey`); `GET /device/v1/announcements` → `200`, 2 rows, both agreeing with their frames, both Ed25519-verified against the organizer public key |

Device read-back, verbatim (`node tools/qa/announce_compose_probe.mjs --fail-on-drop`):

```
POST /device/v1/enroll -> 201 token_kind=install_pubkey src_id=3d0848a264c9ebee
GET /device/v1/announcements (device bearer) -> 200, 2 row(s), server_time=1797137566

- "Main Stage running 10 minutes late"
    desk row : created_at=1797137542 ttl_sec=300 expires_ts=1797137842  (=> organizer expiry 300 s)
    signed   : created_at=1797137542 ttl_sec=300 expires_at=1797137842  (189 B BCAST 0x03)
    phone    : signature verified against key 1, src_id bound
    verdict  : phone shows it   [server-reported verify: {"ok":true,"key_id":1}]
- "Water point near Main Stage is closed"
    desk row : created_at=1797137535 ttl_sec=3599 expires_ts=1797141134  (=> organizer expiry 3599 s)
    signed   : created_at=1797137535 ttl_sec=3599 expires_at=1797141134  (211 B BCAST 0x03)
    phone    : signature verified against key 1, src_id bound
    verdict  : phone shows it   [server-reported verify: {"ok":true,"key_id":1}]

2 shown by a phone, 0 dropped by the iOS receive gate
```

(`3599`, not `3600`, because the desk computes `expires_ts` from the browser clock and the service
signs `expires_ts - created_at`. It is the same instant the desk showed; the ±1 s is the network hop.)

---

## 3. Defects found and fixed

### 3.1 The organizer's expiry never reached the signature — every non-30-minute announcement was dropped by iOS

**Reproduced against `origin/main@62d3969`** with the desk's own default compose payload (60 minutes):

```
$ POST /org/v1/announcements {"title":"Water point near Main Stage is closed","body":"…","priority":1,
                              "audience":{"kind":"all"},"expires_ts":<now+3600>}      # -> 201
POST answer (origin/main): ttl_sec=1800 expires_ts=<now+3600> created_at=<now>          # self-contradictory

- "Water point near Main Stage is closed"
    desk row : created_at=1797137606 ttl_sec=3600 expires_ts=1797141206  (=> organizer expiry 3600 s)
    signed   : created_at=1797137606 ttl_sec=1800 expires_at=1797139406  (211 B BCAST 0x03)
    verdict  : iOS DROPS IT: ttl_sec 3600 != frame 1800; expires_ts 1797141206 != frame 1797139406
0 shown by a phone, 1 dropped by the iOS receive gate
```

**Cause.** `server/org/server.mjs` signed `announcement.ttlSec ?? ORG_CONSTANTS.announcementTtlSec`
(pre-fix line 692). The desk never sends `ttl_sec` — `organizer-web/domain.js`
(`validateAnnouncement`) sends the absolute `expires_ts` — so the frame was always signed with the
1800 s default while the row kept the chosen instant. `GET /device/v1/announcements` then reports
`ttl_sec = expires_ts - created_at` (line 1222), i.e. the chosen value.

**Why that is a bug and not a cosmetic mismatch.** A phone receives both statements in one row, and
the iOS receive gate rejects the row when either disagrees with the frame —
`ios/LinkUp/Models/AnnouncementsSync.swift:189-190` (`AnnouncementDTO.verifiedAnnouncement`):
`if let ttlSec, ttlSec != Int(frame.ttlSec) { return nil }`. So the desk said *"Announcement sent. The
server signed the frame"*, the history said **Signed**, and the phone showed nothing. The composer's
**default** (60 min) was one of the dropped values — only an expiry of exactly 30 minutes happened to
agree. Android reads `expires_ts` only (`DeviceApiDto.kt:312`), so it kept showing the row, which is
why this could look correct on one platform and be empty on the other.

**Fix** (`server/org/server.mjs:692-719`): the TTL that is signed is derived from the instant the desk
chose — `ttlSec = clamp(expires_ts - at, 1, 21600)` — and `expires_ts` is re-derived as
`at + ttlSec`, so the POST answer, the stored row, the desk history and the signed frame state one
expiry. An explicit `ttl_sec` still wins (frozen rule), the server still owns the ceiling and the
default (a 24 h request is clamped to 21600 s), and the wire layout is unchanged.

**Also fixed in the same path** (`organizer-web/`):

- the composer's expiry field accepted up to `1440` minutes (24 h) while the service signs at most
  6 h — `index.html` now caps it at `360`, `domain.js` (`MAX_EXPIRY_MINUTES`) refuses more with a
  sentence the organizer can act on, so the desk cannot ask for a lifetime the server would have to
  shorten behind it;
- the history row rendered only the first line of a published announcement, so the body the organizer
  wrote could not be confirmed from the desk. `app.js`/`styles.css` now render it
  (`mapAnnouncement` already carried `body`; `describeSendResult` now carries it too for the
  just-sent row).

**Regression tests:** `server/org/server.test.mjs` → *"regression: the signed TTL follows the desk
expiry, and the device row agrees with the frame"* (all three announcement shapes, the 60-minute
default, the 6 h clamp, a past expiry, and an explicit `ttl_sec`; asserts desk answer == frame ==
device row, with the frame still verifying); `organizer-web/domain.test.js` → ceiling + sent-row body.

### 3.2 A cross-origin desk could not sign out, but said it had

**Reproduced:** click *Sign out* in the desk served from `:8123` against the service on `:8788`:

```
Access to fetch at 'http://127.0.0.1:8788/org/v1/session' from origin 'http://127.0.0.1:8123' has been
blocked by CORS policy: Method DELETE is not allowed by Access-Control-Allow-Methods in preflight
```

The preflight advertised `GET,POST,PATCH,OPTIONS` (`server/org/server.mjs`, pre-fix line 1264) while
the frozen surface has `DELETE /org/v1/session` (§6 #1). Chromium refused the request, `api.logout()`
swallowed it (`organizer-web/api.js:156`), and the desk printed *"Signed out. The session token was
revoked on the server."* while the token stayed valid for its full 12 h. Same-origin deployments
(nginx) never see this; the documented `?api=` dev/staging mode does.

**Fix** (`server/org/server.mjs:1266-1269`): `DELETE` added to `access-control-allow-methods`.
**Regression tests:** `server/org/server.test.mjs` → *"regression: the preflight advertises DELETE and
the session really is revoked"* (preflight header, `204` on revoke, and the token is `401` afterwards),
plus the existing CORS assertion updated to the new header value.

---

## 4. Test runs on this branch

```
$ node --test server/org/*.test.mjs
# tests 103   # pass 103   # fail 0

$ node --test organizer-web/domain.test.js organizer-web/api.test.js organizer-web/poll.test.js \
       organizer-web/labels.test.js organizer-web/a11y.test.js organizer-web/seed.test.mjs
# tests 87    # pass 87    # fail 0

$ node tools/qa/announce_compose_probe.mjs --fail-on-drop        # against the local service
2 shown by a phone, 0 dropped by the iOS receive gate             # exit 0
```

`tools/qa/announce_compose_probe.mjs` is dependency-free (`node:` + `core/reports`): it enrolls a
throwaway install, fetches the device feed, and applies the iOS receive gate byte-for-byte
(`ttl_sec`/`expires_ts`/`created_at` vs the frame, plus `key_id`, `src_id` and the Ed25519 signature
when `QA_ORG_PK_HEX=<key_id>:<64 hex>` is set). It is **not** in CI, because it needs a running
service.

---

## 5. Operator steps for the live desk (human lead)

Live origin: `https://linkup.zuik.us.to` (CT120 behind the CT100 proxy, Cloudflare in front; see
`docs/ops/ORG-DESK-QA.md` for the host notes and the documented `mara.desk` account). Use a browser
user agent — Cloudflare answers a plain client with `403 error code: 1010`.

**I did not perform any of these live writes.** They are listed for you to run, in this order.

### 5.1 Before writing anything: is the live desk the build with the fix?

```bash
UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36'
H=https://linkup.zuik.us.to
curl -sS -A "$UA" "$H/org/v1/announcements?since=0" -w '\nHTTP %{http_code}\n'   # 401 without a token: alive
```

Then sign in and publish **one** announcement with the desk UI (`$H/`, the composer at section 04):

1. Title `QA compose check` / message `This announcement proves the organizer desk can publish.`
   Priority `Routine`, audience `Everyone at the venue`, **Expires in minutes: 5**.
2. Press **Send announcement**. Expect the status line
   *"Announcement sent. The server signed the frame (NNN B); phones verify it like every broadcast."*
3. In **Published announcements**, the new row must show the title, the body, `Signed`, `Routine`,
   `Everyone at the venue` and — this is the check — a frame detail line whose TTL is
   **`300 s TTL`**, not `1800 s TTL`.

* `300 s TTL` → **the live desk runs this fix.** Proceed.
* `1800 s TTL` → **the live desk is the pre-fix build.** The announcement is published and the desk
  will claim it is fine, but every iPhone will discard it (§3.1). Treat the desk as unable to publish
  anything that reaches iOS until CT120 is redeployed with this branch; on Android it will still be
  shown. Re-publish after the deploy: rows published before it keep their 1800 s frame.

### 5.2 Device read-back (read-only apart from one enroll)

```bash
# a throwaway install key, the same bearer a phone enrols (§5.0: the token IS the install pubkey)
node tools/qa/announce_compose_probe.mjs                 # QA_API defaults to http://127.0.0.1:8788
QA_API=$H QA_ORG_PK_HEX=1:fc7eba49104204372c61ffc0228da2427e89de23bc103f316d01f9eee8da249b \
  node tools/qa/announce_compose_probe.mjs
```

Note that this **writes one row** to `devices` on the live host (an enrollment for a synthetic
install key; it publishes nothing and reads only announcements). If that write is not acceptable, do
not run it — instead read the feed with any already-enrolled device token:
`curl -sS -A "$UA" -H "authorization: Bearer <install pubkey hex>" "$H/device/v1/announcements?since=0"`.

Expected for the announcement from §5.1, with the live key pinned:

```
    desk row : … ttl_sec=300 expires_ts=…        (=> organizer expiry 300 s)
    signed   : … ttl_sec=300 expires_at=…        (NNN B BCAST 0x03)
    phone    : signature verified against key 1, src_id bound
    verdict  : phone shows it
```

`signature verified against key 1` is the desk key `fc7eba49…` (public by design, seed never exposed)
— the same key both app trust stores must carry.

### 5.3 What the desk-side fix does and does not change for the live desk

* Does: the next announcement you publish carries the expiry you chose, and its history row states
  the same number.
* Does not: touch any existing row. Announcements already on live keep the TTL they were signed with.
* Does not: put a key in either app's trust store, so a **stock phone still cannot verify a desk
  announcement** (§6).

### 5.4 What would indicate the live desk is broken

| Symptom | Meaning |
|---|---|
| *Send announcement* answers non-201, or the status line reads *could not be confirmed* / *not sent* | the compose path is broken on the deployed build; note the status line and `POST /org/v1/announcements` code |
| History TTL ≠ the expiry you chose (e.g. `1800 s TTL` for a 5-minute announcement) | the deployed build lacks this fix — announcements reach Android but not iOS (§3.1) |
| A published row shows `Signature unverified` / `Signature invalid`, or `verify {ok:false,signal…}` | the desk's signing key or `org_keys` on CT120 is wrong; phones will drop it too |
| Title renders as `alert announcement` or the body is missing | `ANNOUNCE-DESK-TEXT` is not deployed on CT120 |
| `GET /org/v1/announcements` fails while a publish succeeded | the history read is broken; the announcement still exists — do not re-publish |
| `GET /org/v1/heat` → `503 heatmap_unavailable` | **pre-existing, unrelated** to announcements (`ORG-DESK-QA.md` D1); the desk degrades correctly |
| Sign out from a desk opened with `?api=` stays signed in server-side | the deployed build lacks the DELETE preflight fix (§3.2) — same-origin deployments are unaffected |

---

## 6. What this host could not verify (device / Mac only)

1. **A stock phone cannot verify a desk announcement at all yet.** Both trust stores are `[]`
   (`android/app/src/main/assets/org_keys.json`, `ios/LinkUp/Resources/org_keys.json`), so
   `OrganizerKeyStore.verify` answers `unknown key_id 1` and the receive path drops the row before the
   TTL check even matters. Fixing that is the *fetch-the-public-key-from-the-web* work the lead asked
   for (`feat/announce-key-trust` has a debug anchor + a runtime paste); it is not in this branch.
2. **The iOS receive gate was replicated, not executed.** `AnnouncementsSync.verifiedAnnouncement` was
   re-implemented in `tools/qa/announce_compose_probe.mjs` (same comparisons), because Swift/iOS
   Simulator needs macOS. Running `xcodebuild … test` on a Mac against a service booted from this
   branch is the remaining step for the iOS half.
3. **The Android path was read, not run**: `DeviceApiDto.readAnnouncements` consumes `expires_ts` only,
   and no instrumentation test was executed here (`gradle -p android :app:testDebugUnitTest` needs the
   Android SDK; `:app:assembleDebug` was not run for this change).
4. **A real BLE relay hop was not exercised**: announcements were fetched over the device *HTTP* route,
   not overheard as a BCAST frame between two phones.
5. **The live desk was not written to** (see §5) and CT118/CT120 were never contacted.
