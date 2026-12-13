# Beach Please × LinkUp — what drops into your app, and what it costs

**Task:** `fc59c1b1` BEACH-PLEASE-INTEGRATION (docs only, no code). **Branch:** `docs/beach-please-integration`
off `origin/feat/field-build-all` @ `7ef200e`. Every file path, route and test count below was re-run or
re-read on this tree on 2026-12-13; the count table is §6, and nothing in this page is promoted from
"merged" to "works on a phone".

Beach Please is not hypothetical for us: it is already a venue in the product —
`fixtures/map/venues.json` carries `id: "beach_please"` (`BEACH PLEASE (Costinesti, Constanta)`, centre
`43.961921 / 28.647915`), its `selection_bbox` sits **strictly inside** Nibiru's, and the phones already
select and attribute it (`core/map/venues.mjs` `pickVenueForFix`, `core/reports/venue_bounds.mjs`,
`android/app/src/main/java/org/linkup/app/map/VenueCatalog.kt` fallback entry). Precisely what that buys
today: a beach fix is **accepted** by the desk service (admission is the union of every venue box —
`core/reports/report.mjs` `inBounds` → `inAnyVenueBounds`), and the **phone** labels it `beach_please` by the
tightest-containing-box rule. What is missing is attribution on the far side: no desk route or DTO carries a
`venue_id` or a `zone_id` yet (§3 G2, G3) — which is exactly the kind of thing an integration conversation
turns on.

---

# Page 1 — the pitch

## What we put on the sand

Four things, all working **off the network**, which is the only reason any of them survive a crowded beach where the
guest network is the first thing to die:

1. **The organizer can say one thing to everyone, and it arrives.** A signed announcement leaves the desk,
   reaches phones over the internet *or* phone-to-phone over Bluetooth, and every phone verifies the
   signature itself. A message that went through three strangers' phones is byte-identical to the one the
   organizer typed, and a message nobody signed is dropped. "Water point closed, use the bar at the north
   gate" now has a way to reach the person lying face-down at the far end of the sand.
2. **Friends find each other by distance, and the app is honest about which trick it is using.** Up close
   (1–15 m) UWB gives metres and a direction; further out GPS + BLE signal strength give a range band and a
   live arrow; with no radio contact at all, an encrypted blind mailbox over the internet carries a
   still-fresh position between the two phones. When the app cannot do something it says so instead of
   drawing a confident arrow into the sea.
3. **Guests report to the organizers in one tap, and other guests confirm it.** Ten structured categories
   (medical, fight, lost person, blocked exit, no water, …), each with its own confirmation threshold and
   lifetime. Three "yes" votes on a medical report escalate it; 25 on "no water". No free text, no photos,
   no identity — which is why people actually use it.
4. **The operator gets a desk, not a dashboard mockup.** Live report queue with vote counts and expiry, a
   map, a crowd-heat panel, an announcement composer with a preview and an audit trail, and the venue/POI
   status list — served by a single small Node service with one command to install and one to roll back.

## What Beach Please gets out of it

- **A reason to open the app on the beach**, where their guests' own group chats fail: the announcements tab
  and the find-a-friend radar both work in Airplane Mode with Bluetooth on.
- **Nothing to re-architect.** The consumers are one BLE/HTTP protocol and a set of pure modules with golden
  vectors; the server side is two HTTP surfaces (`/device/v1` for phones, `/org/v1` for the desk). Your app
  keeps its accounts, its navigation, its look.
- **A privacy story they can print.** No accounts on our side, no analytics, no raw location stored, crowd
  data sent as a bucket not a head count, the NET-LOC mailbox server seeing an opaque rotating id and
  ciphertext. The phone's identity is an anonymous per-install Ed25519 key it generates itself.
- **A venue-shaped door.** The beach is already a venue with its own box and attribution; the work left is a
  zone catalogue for the sand, not a new platform.

## What it is not (say this in the first five minutes)

- **Not a push-notification system.** Announcements are *pull + peer relay*, by design and by ruling — no
  APNs, no FCM, no WebPush (`docs/ops/ORGANIZER-PLATFORM.md` §14 #5). If Beach Please wants "phone buzzes
  in the pocket while the app is closed", that is their push channel delivering a pointer to our frame, or it
  does not exist.
- **Not accounts.** We have no user records. Their account system stays theirs; the binding to an install key
  happens on the phone, never on our server.
- **Not one service for many venues.** The clients are multi-venue; the server is one venue, one signing key,
  one desk (§3 G2). Beach Please as the *only* venue is a clean fit; Beach Please *and* Nibiru on one desk is
  a facade we would have to build.
- **Not open source in the permissive sense.** The repository is **AGPL-3.0** (`LICENSE`). An app that ships
  our code triggers network-copyleft obligations. That is a business conversation, not a footnote (§3 G5).

---

# Page 2 — technical mapping

## 2.1 The two surfaces, and the four capabilities

```
                          ┌──────────────────────────────┐
  guest phone (your app)  │  core/* pure modules         │  desk (our web app / your back office)
  ┌────────────────────┐  │  reports · heatmap · announce │  ┌─────────────────────────┐
  │ BLE 1-2 hop relay  │◄─┤  radar · uwb · netloc · meet  ├─►│ organizer-web (panels)  │
  │ UWB / GPS / RSSI   │  └──────────────────────────────┘  │  composer · queue ·map  │
  └─────┬──────────────┘                                    └───────────┬─────────────┘
        │  HTTPS  /device/v1/*   (install-key bearer)                    │ HTTPS /org/v1/* (scrypt session)
        └──────────────────────► server/org/server.mjs ◄────────────────┘
                                   SQLite WAL, Ed25519 signing key
        │  HTTPS  /crowd · /grid · /loc/{mailbox}  (anonymous)            │ GET /org/v1/heat (proxy)
        └──────────────────────► server/heatmap/server.mjs ◄─────────────┘
```

| # | Capability | Guest-facing behaviour | Our reference implementation | Transport / route | Reuse | You write |
|---|---|---|---|---|---|---|
| 1 | **Venue announcements** | "Alerts" tab; a signed message with a title, a body, a priority, an audience of everyone or selected zones | `server/org/announce.mjs` (`buildAlertFrame`, `verifyAnnouncementFrame`, `validateAnnouncement`), `core/reports/report.mjs` (`signedBytes`, `encodeHeader`), `docs/SPEC.md` §5.1/§5.3/§7.1 | Desk: `POST`/`GET /org/v1/announcements`. Phone: `GET /device/v1/announcements?since=`. Pubkey: `GET /org/v1/keys`. Offline: BLE relay, `max_hops ≤ 2` | **As-is.** Frame build/verify/relay are complete on both platforms (`ios/LinkUp/Protocol/RelayEngine.swift`, `android/app/src/main/java/org/linkup/app/protocol/RelayEngine.kt`, ingest gate `core/announce/ingest.mjs`) | The screen, and the mapping of an announcement to *their* notification/section. If their CMS authors announcements, that is a 20-line adapter onto our POST body |
| 2 | **Friend finding — up close (1–15 m)** | Metre-class distance and a direction arrow to one consented friend | `core/uwb/uwb.mjs` (capability negotiate, fix freshness, `displayState`/`fallbackState`), `docs/spec/UWB-CAPABILITY.md`, `docs/spec/UWB-FINDING.md`; iOS `ios/LinkUp/Radar/*` (NearbyInteraction), Android `android/app/src/main/java/org/linkup/app/radar/PrecisionRanging.kt` | Local radio only; nothing leaves the two phones | **As-is** where the hardware exists. The fallback decision is already specified, not invented per screen | Consent UI, and acceptance that iPhone 11+ / UWB-capable Android only (§3 G6) |
| 3 | **Friend finding — far (15 m–several hundred m)** | Range band + live compass arrow, "getting warmer" wording | `core/radar/fuse.mjs` (`plotR6Fused`), `core/radar/compass.mjs` (wedge, `distanceText`), `core/radar/assist.mjs` (own-fix repair), `core/signal/` (Kalman RSSI → distance, compass gate), `core/ranging/velocity_bearing.mjs` (is it walking towards me?); spec `docs/spec/RADAR-3.md`, `FIND-COMPASS.md`, `LOC-FUSE.md`, `LOC-RSSI-EST.md` | Local BLE + GPS; the plot never leaves the phone | **As-is** (models + vectors are shared by both ports) | Their map/screen; the honesty rules ("no bearing from a stale fix") are already encoded |
| 4 | **Friend finding — no radio contact** | A still-fresh friend position when the two phones are out of BLE range but both online | `core/netloc/netloc.mjs` (blind mailbox: rotating id per 15 min, 120 s TTL, sealed payload), `docs/spec/RADAR-3.md` §NET | `PUT`/`GET /loc/{mailbox-id}` on `server/heatmap/server.mjs` | **As-is** (module + server route + vectors) | Nothing, if you accept our uplink host — or host `server/heatmap/server.mjs` yourself |
| 5 | **Guest reports** | One-tap category from a map or a list; visible vote counts; "resolved" tells the reporter it was handled | `core/reports/report.mjs` (LOW-6: 10 categories, thresholds, TTLs, frame + vote + resolve), `server/org/reports.mjs`, `docs/spec/LOW-6.md` | Phone `POST /device/v1/frames` (frame also relayed over BLE), `GET /device/v1/reports/active?since=`. Desk `GET /org/v1/reports`, `PATCH /org/v1/reports/{id}` → signed RESOLVE back to phones | **As-is** for submit/vote/resolve; admission is per-venue (`inAnyVenueBounds`) so the beach box already accepts | Their category labels/i18n; their location permission copy |
| 6 | **Reports with zone filters** | Operator filters the queue by "Zone 4 — Main Stage" | Desk side: `organizer-web/domain.js` (`visibleReports` zone filter, `zoneLabel`), zone catalogue `fixtures/map/heat_zones.json` (32 Nibiru zones) | `GET /org/v1/reports` (**no `zone_id` in the DTO — see §3 G3**) | **Needs work**: zones exist for heat + announcement audiences, not for reports | Nothing yet — this is our gap to close, not yours |
| 7 | **Crowd heat** | Coloured zones on the venue map, coarse by design ("a few hundred", never "312 people") | `core/heatmap/heatmap.mjs` (zones, signed HEATMAP frame) + `core/heatmap/grid.mjs` (v2 4×4 cells), `core/signal/hll.mjs`, specs `docs/spec/HEAT.md`, `HEAT-GRID.md` | Phone uplink `POST /crowd` (anonymous bucket, no id/lat/lon), `POST /grid` behind `HEAT_GRID=1`; phone receive via `GET /heatmap`, `GET /grid?cell=` or BLE | **As-is** protocol/aggregation; **your** zone polygons for the beach | A `heat_zones.json` for the sand (see §3 G3) |
| 8 | **The operator desk** | — | `organizer-web/` (login, report queue + detail, map, heat panel, announcement composer + history, venue/POI status), `server/org/` (SQLite WAL, scrypt, roles `organizer`/`lead`, audit table), `deploy/org/` (one command + verify gate + rollback) | `/org/v1/{session,reports,announcements,heat,venues,pois}` — nine contract routes plus the `health`/`keys` facilities, frozen in `docs/ops/ORGANIZER-PLATFORM.md` §5–§6 | **As-is** if our desk is acceptable; **facade** if it must live inside their back office (every panel reads those routes) | Their SSO in front of it, or an adapter from these routes into their admin UI |

## 2.2 The three integration shapes

| Shape | What you run | What you write | Best when |
|---|---|---|---|
| **A — embed the modules** | Nothing of ours | Port/consume `core/*` (or the Kotlin/Swift already in `android/`, `ios/`) and point them at your own backend | You want the guest features without our operator product |
| **B — embed + our two services** | `server/org` (desk) and `server/heatmap` (uplink), both single-file Node, no npm deps | Only the app-side glue and your zone files | Beach Please wants the full loop this season |
| **C — facade** | Our services behind your API | A thin adapter: your auth → `/org/v1/session`, your authoring → `/org/v1/announcements`, your map → `/org/v1/{reports,heat,venues}` | Beach Please already has a back office and wants no second login |

## 2.3 Contracts you can hold us to

- Frames are frozen and byte-exact: announcement BCAST `0x03` (`docs/SPEC.md` §5.1/§5.3/§7.1), LOW-6 report
  `0x03`/vote `0x04`/resolve `0x05` (`docs/spec/LOW-6.md`), HEATMAP + HEAT-GRID (`docs/spec/HEAT.md`,
  `HEAT-GRID.md`), RADAR-3 `LOC` `0x04` (`docs/spec/RADAR-3.md`). Ports are pinned by shared vectors
  (`core/*/traces/*.json`, `tools/check_vectors.mjs`), so "our app" and "your app" cannot drift silently.
- The hosted uplink contract is frozen in `docs/ops/UPLINK-API.md` (v1.1): `GET /health`, `POST /crowd`,
  `GET /heatmap`, `POST /organizer`, `POST`/`GET /grid`, `PUT`/`GET /loc/{mailbox}`, with the privacy
  invariants in its §10.
- The desk contract is `docs/ops/ORGANIZER-PLATFORM.md`: four device routes, nine desk routes, and a
  conformance suite (`server/org/conformance.test.mjs`) that fails if a route appears or disappears.

---

# Page 3 — the honest gaps

Numbered, each with what it costs and where the fix would go. None of these is a surprise discovered in the
meeting: they are written down here so the meeting can price them.

| # | Gap | Reality today (checked) | Cost / where it goes |
|---|---|---|---|
| **G1** | **No accounts integration** | Identity is an anonymous per-install Ed25519 key (`android/app/src/main/java/org/linkup/app/ble/AnonymousReportKeyStore.kt`, `ios/LinkUp/Protocol/AnonymousReportKey.swift`); the display name is a local username (`android/app/src/main/java/org/linkup/app/protocol/UsernameValidator.kt`); friendship is QR-paired (`PairingEngine.kt`/`.swift`). Nothing on our server knows a person. | Deliberate privacy property, not a missing feature. If Beach Please needs "this is my account", the binding `their user id ↔ install pubkey` lives **on the phone** or in *their* backend. Do not ask our server to store it. |
| **G2** | **No multi-venue server** | `server/org` is one venue: one signing key, one zone file (`ORG_HEAT_ZONES_PATH` default `fixtures/map/heat_zones.json`), one desk, and `GET /org/v1/venues` returns a single `venue` name — `server/org/server.mjs`, `venue: zonesDoc.venue ?? zonesDoc.name ?? 'nibiru'`. No route or DTO carries a `venue_id`. The *clients* are multi-venue (venue selector + bounds). | One beach deployment is clean. Beach Please + Nibiru on one desk needs a `venue_id` column, a per-venue zone file and scoped queries — a real (but contained) piece of work, ~2–3 days + tests. |
| **G3** | **The beach has no zone catalogue, and reports have no zone at all** | `heat_zones.json` is 32 **Nibiru** zones (`venue: "NIBIRU …"`); the Beach Please fallback entry has `hasHeatmap: false`. Separately — measured on this tree — `GET /org/v1/reports` returns **no `zone_id`**, so the desk's Zone filter returns 0 rows: DTO keys `age_sec, category, category_name, created_at, expires_at, expires_in_sec, id, lat, lon, no, report_id, …, state, status, threshold, ttl_sec, votes_to_threshold, yes`; `visibleReports({zone:"0"})` → `0 row(s)`, `{zone:"all"}` → `1 row(s)`. | Zone polygons for the sand: a mapping session with the venue (~1 day). Then two small changes: per-venue zone file, and point-in-polygon attribution for reports — the geometry code already exists (`core/heatmap/heatmap.mjs` `pointInPolygon`, `core/heatmap/grid.mjs`). |
| **G4** | **No push notifications** | `docs/ops/ORGANIZER-PLATFORM.md` §14 #5: "No push notifications (APNs/FCM/WebPush). Announcements are pull + BLE relay." | If a phone must buzz with the app closed, that is Beach Please's own push channel carrying an id, with the phone fetching the signed frame. Our frame stays the payload; we will not add a push SDK (and `docs/ops/UPLINK-API.md` §11 forbids assuming one). |
| **G5** | **Licences** | Repo: **AGPL-3.0** (`LICENSE`). Map geometry: **ODbL 1.0** with visible `"© OpenStreetMap contributors"` (already in `fixtures/map/heat_zones.json` `attribution`, `nibiru.geojson` metadata; see `docs/MAP_SOURCES.md` §3). The venue's own official map is **All Rights Reserved** — we do not ship it. | Three separate conversations: (a) AGPL network-copyleft vs their app's licence — the real blocker, and a lawyer question, not an engineering one; (b) ODbL attribution stays visible on the beach map; (c) do not trace the venue's artwork unless they say yes in writing. |
| **G6** | **UWB is a hardware lottery** | UWB is optional and foreground-only by contract (`docs/spec/UWB-CAPABILITY.md` §1): iPhone 11+ with NearbyInteraction; Android depends on the device's precision-ranging support. Everything degrades to BLE range bands. | No work — but say it out loud, and never demo a UWB arrow on a phone that does not have it. |
| **G7** | **Reports carry no free text and no photos** | The LOW-6 report payload is a category byte + 1e-6 coordinates (44 bytes) and nothing else: 10 integer categories, no note, no photo, no severity. `docs/ops/ORGANIZER-PLATFORM.md` §14 #2 and #4 pin it as a ruling, not a backlog item; the announcement validator still rejects `title`/`body` sent *alongside* `kind:"alert"` by name (`server/org/announce.mjs` `SUPERSEDED_FIELDS`). | If Beach Please wants "describe the problem", that is a spec change with a privacy review (free text on the wire is a different product), not a UI toggle. |
| **G8** | **One desk credential model, and heat is a separate deployment** | Desk auth is scrypt users with roles `organizer`/`lead` and an opaque bearer; the kit provisions a single named operator (`deploy/org/install.sh`, `DESK_USER="lead"`). Heat runs as its own service: `GET /org/v1/heat` answers **`503 heat_not_deployed`** on a stack without it (`server/org/server.mjs`), rather than inventing levels. | Multiple named operators: create users via `POST /org/v1/users` (lead role) — available today. Heat on the beach: deploy `server/heatmap` with `HEAT_GRID=1` and a beach zone file (G3). |
| **G9** | **No analytics, no telemetry, no crash reporting** | Zero third-party SDKs in both builds (`docs/audit/BUGHUNT-5.md`), no identity to attribute anything to anyway. | If Beach Please needs adoption numbers, the counter has to be designed (it is a privacy decision) — we will not bolt on a tracker. |
| **G10** | **What is proven, and on what** | Core modules: shared vectors + suites, counts in §6 (re-run on this branch). Android: JUnit suites. iOS: XCTest suites **written but not executed on this host** (Fedora, no Xcode). Physical two-phone runs are documented as *human steps*, not automated evidence (`docs/DEMO-STATUS.md` §2.4, `docs/TEST_MATRIX.md`). | Plan one joint field rehearsal on the actual beach before promising anything on stage. Cross-platform QR pairing in venue light is the weakest link we know of. |

## What we need from Beach Please to make this concrete

1. **The sand's geometry** — a polygon (or 6–10 zone polygons) for the beach frontage, plus the names they
   actually use ("main stage", "the bar", "north gate"). That unblocks G3 and gives the desk its zone filter.
2. **Which phones in their guests' hands** — UWB-capable share decides whether the "walk me to my friend"
   arrow is the headline or a bonus.
3. **Their licence position on AGPL-3.0**, and whether the desk lives in our web app or their back office
   (shapes B vs C in §2.2).
4. **Whether they want a push notification**, and if so whose channel carries it (G4).
5. **One operator to name** — the desk needs a human, and the announcement composer is the whole point.

---

## 6. Test counts on this tree (re-run, not quoted)

`node --test <file>` on `docs/beach-please-integration` @ `7ef200e`:

| suite | pass | | suite | pass |
|---|---|---|---|---|
| `core/reports/report.test.mjs` | 8 | | `core/radar/fuse.test.mjs` | 12 |
| `core/reports/venue_bounds.test.mjs` | 16 | | `core/radar/compass.test.mjs` | 11 |
| `core/announce/ingest.test.mjs` | 27 | | `core/radar/assist.test.mjs` | 5 |
| `core/relay/relay.test.mjs` | 17 | | `core/radar/radar3.test.mjs` | 10 |
| `core/uwb/uwb.test.mjs` | 6 | | `core/radar/radar6.test.mjs` | 18 |
| `core/netloc/netloc.test.mjs` | 6 | | `core/radar/warmth.test.mjs` | 13 |
| `core/meet/pin_link.test.mjs` | 16 | | `core/radar/walk.test.mjs` | 16 |
| `core/meet/meet_link.test.mjs` | 4 | | `core/radar/rssi_est.test.mjs` | 8 |
| `core/heatmap/heatmap.test.mjs` | 10 | | `core/radar/indoor_fix.test.mjs` | 21 |
| `core/heatmap/grid.test.mjs` | 26 | | `core/ranging/velocity_bearing.test.mjs` | 11 |
| `core/heatmap/crowd_key.test.mjs` | 4 | | `core/signal/signal.test.mjs` | 15 |
| `core/map/venues.test.mjs` | 4 | | `core/signal/windowed_hll.test.mjs` | 6 |
| | | | `core/signal/cal2_rssi.test.mjs` | 5 |

Server side, one run:

```
$ node --test server/org/server.test.mjs server/org/conformance.test.mjs server/org/announce.e2e.test.mjs server/heatmap/server.test.mjs
# tests 153
# pass 153
# fail 0
```

`server/org/conformance.test.mjs` is the one to quote at their CTO: it walks the frozen route list and fails
if a route the contract names is missing or a route it retired reappears.

## 7. Where to read more (one hop each)

| Question | File |
|---|---|
| What a phone actually verifies | `docs/ops/ANNOUNCE-KEY-TRUST.md`, `server/org/keys.mjs` (`GET /org/v1/keys`) |
| How an announcement arrives offline | `docs/ANNOUNCE-PEER-RELAY.md` |
| Reports, votes, thresholds, privacy | `docs/spec/LOW-6.md` |
| Heat and grid | `docs/spec/HEAT.md`, `docs/spec/HEAT-GRID.md` |
| Radar, find, NET-LOC | `docs/spec/RADAR-3.md`, `FIND-COMPASS.md`, `UWB-FINDING.md`, `UWB-CAPABILITY.md` |
| Desk routes (frozen) | `docs/ops/ORGANIZER-PLATFORM.md` §5–§6 |
| Uplink routes (frozen, incl. privacy invariants) | `docs/ops/UPLINK-API.md` §4–§11 |
| What is proven vs assumed, today | `docs/DEMO-STATUS.md` |
| Install on their host, in one command | `docs/ops/ORG-DEPLOY.md`, `deploy/org/install.sh`, `deploy/org/verify.sh` |
| Map data provenance and licensing | `docs/MAP_SOURCES.md` §1–§3 |
