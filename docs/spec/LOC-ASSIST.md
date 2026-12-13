# LOC-ASSIST: where am I, from nearby LinkUp phones that know where they are

**Task:** `0fff0301` (human-lead request, field test at Sala Halo). **Status:** phase 1 implemented
(core + iOS; Android port follows). Phase 2 is a **draft** and needs human-lead approval before any code.

Problem: indoors (Sala Halo) the phone has no GPS fix, a stale one, or a confident-but-wrong Wi-Fi fix
(LOC-FAR `6db53ab1`). The map then cannot show "you are here", and the venue picker stays on the default.

## Phase 1 — friends as anchors (no wire change)

Inputs are things the phone already has:

- its own fix (`lat`, `lon`, `accuracyM`, `age`), plus `indoorWrong` = LOC-FAR fired for any friend
  (a strong fresh BLE RSSI contradicted a far GPS distance, LOC-FUSE §8);
- for each paired friend: the friend's latest LOC fix (BLE LOC or NET-LOC, receive clock `rxAt`) and our
  own CAL-2 Kalman RSSI to that friend (`rssiDbm`, `rssiAgeSec`) with its RSSI distance (`rssiDistanceM`).

Reference: `core/radar/assist.mjs` (`assistOwnPosition`), vectors `core/radar/traces/assist_vectors.json`
(`node core/radar/gen_assist.mjs [--check]`), tests `core/radar/assist.test.mjs`.

### When it runs

Assist runs only when the own fix is **not usable**: missing, `age > 10 s`, `accuracyM > 50 m`, or
`indoorWrong`. A usable own fix always wins (`gps_good_no_assist`).

### Anchors

A friend is an anchor when all hold (`LOC_ASSIST` constants):

| Check | Value |
|---|---|
| fix age `now - rxAt` | `0 … 60 s` (NET-LOC TTL) |
| fix accuracy | `0 < acc ≤ 30 m` |
| RSSI age | `0 … 10 s` |
| RSSI | `≥ −80 dBm` (inclusive) |
| RSSI distance | finite, `≥ 0` |

At most 8 anchors, strongest RSSI first (ties: id ascending).

### Estimate

- **1 anchor:** my position = the anchor's position, accuracy `max(3, acc + rssiDistance)`, method `single`.
- **≥ 2 anchors:** weighted least squares on `Σ w (|P − Aᵢ| − dᵢ)²` in a local tangent plane centred on
  the strongest anchor (x east, y north, `R = 6371000`), `w = 1 / (accᵢ + max(1, dᵢ))²`; start at the
  weighted centroid; 20 fixed Gauss–Newton steps with a tiny Levenberg damping `1e-6 · Σw` on both
  diagonals (keeps collinear anchors defined), stop early when the step `< 1e-4 m`. Accuracy
  `max(3, √(Σ w·resᵢ² / Σw) + Σ w·accᵢ / Σw)`, method `multi`.

Every vector also records `errorToTruthM`; the test asserts the truth is always inside the circle.

### Use

- **Map:** an "Approximate position, via nearby friends" dot with its accuracy circle and that label, visually
  distinct from the GPS dot (never shown as a precise GPS position).
- **Venue picker:** the automatic venue selection uses the assisted position when the own fix is not
  usable (Sala Halo when inside its `selection_bbox`). A manual pick still wins.

### Privacy and wire

- **Local only.** The assisted position is never put in a LOC frame, NET-LOC mailbox, report, heat map,
  or any other upload or relay. Radar sharing keeps using only real own fixes (RADAR-3 §3: the sender
  needs its own fresh fix; with none it sends `FLAG_NO_FIX`).
- Not persisted; recomputed from RAM state.
- Not logged with coordinates.

### Ports

| Port | Code | Tests |
|---|---|---|
| iOS | `ios/LinkUp/Signal/LocAssist.swift`; `AppState.refreshLocAssist` (runs with the radar sources refresh; anchors = paired friends with a BLE LOC or NET-LOC fix + a BLE sighting; `indoorWrong` = `Radar6.rssiContradictsGps` for any anchor); `FestivalMapView` dot + circle (`map.assistedPosition`); venue pick via `AppState.venueSelectionFix` | `LocAssistVectorTests`, `LocAssistUITests` (`-LinkUpUITestLocAssist`) |
| Android | to do (same vectors) | — |

## Phase 2 — anonymous anchor beacons (DRAFT, needs approval; BLE + privacy change)

Idea: non-friend LinkUp phones with a good fix advertise a **coarse** position so any phone nearby can
locate itself without pairing.

Draft shape: opt-in setting "Help others find their position" (default OFF); a new advert service-data
field with a venue zone id (or a cell quantised to ≥ 25 m), the fix accuracy bucket, and a rotating
random id (rotates ≤ 15 min, never the user id). Receivers use it exactly like a phase 1 anchor.

Threat model (to settle before code):

- **Tracking:** a passive scanner could follow a beacon across the venue. Mitigations: coarse cell
  only, rotating id unlinkable to `userId`, opt-in, stop outside venue bboxes.
- **Spoofing:** a fake beacon could pull phones to a wrong place. Mitigations: never more than one
  vote per id, require ≥ 2 agreeing anchors, cap influence vs friend anchors, show "approximate".
- **Identity leakage:** no name, no key, no user id in the advert; does not reveal friendship graph.
- **Battery / airtime:** adds bytes to an already full advert; needs an advert budget check.

Phase 2 needs a SPEC_CHANGE (new advert field) and the human lead's approval.
