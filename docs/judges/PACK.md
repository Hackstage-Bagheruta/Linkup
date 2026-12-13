# LinkUp — judges pack (one page)

Presented from [`judges-showcase/index.html`](../../judges-showcase/index.html). Everything on
that page is meant to survive a judge asking “show me the code”. This file is the index of proof;
[`STATUS.md`](STATUS.md) is the honest list of what is **not** merged or hosted, and
[`RUNBOOK.md`](RUNBOOK.md) is the live demo order.

## What LinkUp is

An offline-first festival app. Two phones that cannot reach the internet still send each other
messages: the app talks over Bluetooth Low Energy, and any nearby phone running LinkUp can carry a
message one or two hops to its destination store-and-forward style (SPEC §6). When the internet
*is* available, an opt-in uplink can synchronise; the demo runs with Airplane Mode on and Bluetooth
on, so nothing depends on it.

Three surfaces, in order of maturity:

| Surface | State in `main` | Where |
|---|---|---|
| Attendee app (iOS + Android) | merged, builds from `main` | `ios/`, `android/` |
| Organiser desk (browser, sample seed) | merged **prototype**, mocked gateway, no backend | `organizer-web/` |
| Signed organiser announcements / alerts | merged protocol + device path; the desk can only *preview* | `docs/SPEC.md` §7, `ios/LinkUp/Models/AnnouncementsController.swift`, `android/app/src/main/java/org/linkup/app/protocol/OrganizerKeyImport.kt` |

## Judge question → claim → proof

| # | Judge asks | Claim we make | Proof in `main` | Command that proves it here |
|---|---|---|---|---|
| 1 | “Does a message really travel with no internet?” | Store-and-forward relay, max 2 hops, TTL, dedup | `docs/SPEC.md` §6 (line 234), `core/relay/relay.test.mjs` | `node --test core/relay/relay.test.mjs` → 17 tests |
| 2 | “What stops a forged or replayed frame?” | Frame identity, window dedup, mandatory negative cases | `docs/SPEC.md` §5 + §10 (lines 111, 538), `core/signal/signal.test.mjs` | `node --test core/signal/signal.test.mjs` → 15 tests |
| 3 | “Is the radar honest about distance?” | Words, not fake metres; RSSI estimate with wide uncertainty | `core/radar/rssi_est.mjs`, `core/radar/rssi_est.test.mjs`, `ios/LinkUp/Signal/Radar6.swift` | `node --test core/radar/*.test.mjs` → 58 tests |
| 4 | “How do you estimate a crowd without tracking people?” | HyperLogLog sketches, no device identifiers leave the phone | `core/signal/windowed_hll.test.mjs`, `core/heatmap/heatmap.test.mjs` | `node --test core/signal/windowed_hll.test.mjs core/heatmap/heatmap.test.mjs` → 15 tests |
| 5 | “Who is allowed to send an official alert?” | Ed25519-signed organiser broadcast; unsigned frames are dropped | `docs/SPEC.md` §7 (line 299), `core/reports/report.mjs:74` (`verifyEd25519`), `ios/LinkUp/Models/AnnouncementsController.swift:211` | `node --test core/reports/report.test.mjs` → 6 tests |
| 6 | “Does the map need a connection?” | Bundled vector fixture, no tiles, no network calls | `fixtures/map/nibiru.geojson`, `core/map/venues.mjs` | `node --test core/map/venues.test.mjs` → 2 tests |
| 7 | “Can I meet my friend at a place?” | Meeting point encodes a venue id; resolves offline on both platforms | `core/meet/meet_link.mjs`, `docs/spec/MEET-1.md` | `node --test core/meet/meet_link.test.mjs` → 4 tests |
| 8 | “How does pairing work without a server?” | `linkup://pair` payload in a QR code, versioned, length-checked | `docs/SPEC.md` §8 (line 412), `android/app/src/main/java/org/linkup/app/protocol/QrPayloadCodec.kt`, `ios/LinkUpTests/QRScannerTests.swift` | `node --test core/signal/signal.test.mjs` (payload codec) — QR screens themselves need a device build |
| 9 | “Attendees can report a problem?” | Yes: LOW-6 categories, Yes/No confirmations, organiser resolve | `docs/spec/LOW-6.md`, `core/reports/report.mjs`, `ios/LinkUp/Views/IssueReportViews.swift`, `android/app/src/main/java/org/linkup/app/protocol/ReportProtocol.kt` | `node --test core/reports/report.test.mjs` → 6 tests |
| 10 | “What does the organiser actually see?” | A desk with aggregate sample reports and a *preview-only* announcement box | `organizer-web/` (`domain.js`, `mock-service.js`, `fixtures/seed.json`) | `node --test organizer-web/domain.test.js organizer-web/seed.test.mjs` → 12 tests |
| 11 | “Does anything demo-only ship in the release?” | No demo keys, no debug logging, no test hooks in release config | `tools/release_leak_sweep.py` | `python3 tools/release_leak_sweep.py` → `RESULT: PASS`; `python3 tools/test_release_leak_sweep.py` → `NEGATIVE CONTROL OK` |
| 12 | “Where would crowd data come from?” | A Node uplink service (crowd aggregator, `/heatmap`, blind mailbox) with a deploy package | `server/heatmap/server.mjs`, `deploy/uplink/RUNBOOK.md` | `node --test server/heatmap/server.test.mjs` → 20 tests — **merged but not deployed**, every endpoint 404s (see STATUS) |
| 13 | “Show me everything at once.” | 127 core + 20 uplink + 12 desk + 31 python tool tests | `core/**`, `server/heatmap/**`, `organizer-web/**`, `tools/test_*.py` | see the block below |

### The whole check in one block

```sh
node --test core/*/*.test.mjs                                   # 127 tests, 127 pass
node --test server/heatmap/server.test.mjs                      # 20 tests, 20 pass
node --test organizer-web/domain.test.js organizer-web/seed.test.mjs  # 12 tests, 12 pass
node organizer-web/generate_seed.mjs --check                    # seed is byte-identical
python3 tools/test_calibrate.py                                 # 13 tests OK
python3 tools/test_gate2_check.py                               # 18 tests OK
python3 tools/release_leak_sweep.py                             # RESULT: PASS
python3 docs/judges/SHOTS/generate.py --check                   # screenshots + manifest agree
```

Run these from the repository root. Numbers above are what they printed at commit
`docs/judges-pack` was cut from (`main` @ `cd06f57`).

## What a judge must **not** be told

* That the organiser backend, report service or announcement gateway exists. They do not — the
  hosting is static files only. Details and the `404` proof are in [`STATUS.md`](STATUS.md).
* That the phone screenshots are from the current build. They are real iPhone 15 Pro Max captures
  taken at `main @ 13f652f` (see `docs/ui-ref/ios/README.md`), 516 commits older than this pack, so
  on-screen wording can differ.
* That the crowd heatmap on the page is data. It is a drawing with fictional values, marked as such
  on the page itself.

## Screenshots

Every image under [`SHOTS/`](SHOTS/) is regenerated by one command against this checkout — the
organiser desk runs on its deterministic seed, the page renders itself:

```sh
python3 docs/judges/SHOTS/generate.py       # writes the PNGs, MANIFEST.md and provenance.json
```

[`SHOTS/MANIFEST.md`](SHOTS/MANIFEST.md) maps each file to what it shows and the commit it was
generated from. No mockup image is shipped in this pack: the forward-looking ideas stay inside the
page as clearly labelled CSS drawings, because a screenshot of a mock is exactly what a judge would
later mistake for a shipped screen.
