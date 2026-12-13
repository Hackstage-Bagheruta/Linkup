# ANNOUNCE-KEY-FETCH: the phone fetches the desk's public key over HTTPS

Status: **Android half implemented on `feat/android-announce-trust-fetch`**. The iOS half and the server
route are **not** in this branch — see §5. Read this together with `docs/ops/ANNOUNCE-KEY-TRUST.md`,
which covers the two hand-delivered paths (paste/QR = Path A, bundled debug anchor = Path B).

## 1. Why a fetch, and what it replaces

`ANNOUNCE-KEY-TRUST.md` §1 states the problem in bytes: the desk signs with `ORG_SIGNING_SEED_HEX`, a
phone verifies only against a `pk` in its own organizer table (§7.1/§7.2), and no shipped file can hold
the live desk's key because that key is generated on the host (`deploy/org/install.sh` →
`openssl rand -hex 32`). Until now the only ways in were a paste/QR confirmation on each handset (Path A)
or a debug-only anchor baked at compile time (Path B).

The desk's **public** half is not a secret — `tools/org/desk_org_uri.mjs` prints it, and
`GET /org/v1/health` already advertises `org_key_id`. So the phone can simply ask for it, over the same
HTTPS origin it already uses, and verify what it receives. That is what this branch adds for Android.

## 2. The wire contract (what the desk actually serves)

```
GET /org/v1/keys                     no Authorization header, no install identity
200  application/json
```

Copied from `keysResponse()` in `server/org/keys.mjs` (route implemented on `feat/org-keys-endpoint`,
**not deployed** — see §5):

```json
{
  "keys": [
    { "key_id": 1, "pk_hex": "<64 lowercase hex>", "src_id": "332fdabfc91856f6",
      "created_ts": 1797000000, "status": "active" }
  ],
  "authoritative_key_ids": [1],
  "precedence": "server_wins",
  "collisions": [
    { "key_id": 1, "conflicts_with": "debug_bundled_demo_key",
      "bundled_pk_hex": "d75a9801…", "bundled_src_id": "21fe31dfa154a261",
      "served_pk_hex": "fc7eba49…", "served_src_id": "332fdabfc91856f6",
      "resolution": "server_wins" }
  ],
  "server_time": 1797132100
}
```

Read defensively, because this is a network body:

* **`pk_hex`** is the wire spelling (`ORG_KEY_FIELDS`, and what the iOS DTO decodes). The
  `org_keys.json` spelling **`pk`** is accepted too, so a static `keys.json` or a bare array
  (`[{"key_id":1,"pk":"…","label":"…"}]`) works without a server change.
* `key_id` — 1..8 (§7.2 cap). `0` is the self-signed install slot and is refused.
* `src_id` — **optional**; when present it must equal `SHA-256(pk)[0..8]`, the same binding §7.1
  checks on every frame. A mismatch costs only that row.
* `created_ts`, `status`, `authoritative_key_ids`, `collisions`, `server_time` — ignored. No
  `ttl_sec` is sent today; the client then uses its own default (1800 s, see the parity table in §5.1).
* **`precedence` is recorded and never obeyed.** It says `server_wins`, which is the same order this
  client implements — but the client's order comes from the ruling (§4), not from the wire, because a
  body that could set precedence could hand `key_id 1` back to the repo-published demo key.
* Rows are read one at a time (iOS parity): an unusable row costs only itself, a duplicate `key_id`
  keeps the last row, `{}` is a valid "nothing published", and a body that is not JSON — or a `keys`
  that is not an array — is refused whole.

## 3. The four trust rules

Implemented in `OrgKeysFetcher` (`android/app/src/main/java/org/linkup/app/deviceapi/OrgKeysFetcher.kt`),
each one asserted by `OrgKeysFetcherTest`:

1. **HTTPS only, no fallback.** The origin goes through `UplinkConfig.resolve`, the app's single HTTPS
   validator. `http://`, a blank value, userinfo or a path is `NotConfigured` and no socket is opened.
2. **Cached with a TTL that only governs refetching.** Inside the TTL one `Cached` answer and zero
   requests; past it, one request. Expiry never withdraws a key, so *a cached key keeps verifying* and an
   announcement a phone already accepted keeps rendering.
3. **A failed fetch never widens trust.** Transport failure, non-200, unparsable body, bad hex, an
   out-of-range `key_id`, a `src_id` mismatch, a duplicate `key_id`, >8 entries or an absurd `ttl_sec`
   all leave the cached set byte-identical, and a response is accepted **whole or not at all**. A
   verified-looking half-answer is not a trust rule anyone can reason about.
4. **No unverified fallback for display.** The fetcher hands keys to `OrgKeyStore.trustFetched` and
   nothing else. It never produces, caches or shows announcement text, and every frame still has to pass
   `OrgKeyStore.verifyBroadcast` (`src_id` + Ed25519). A wrong fetched key makes a frame *dropped*, never
   *displayed* — asserted end to end through `RelayEngine.onReceiveRaw` in
   `FetchedOrgKeyVerificationTest`.

## 4. Precedence: a fetched key OWNS its `key_id` (fetched beats bundled)

`OrgKeyStore` keeps two tables: the bundled/confirmed-import table and an HTTPS-fetched one. They are
not equal partners. **For a `key_id` the fetched set publishes, only the fetched key is consulted**;
the bundled/imported entry at that id is shadowed and can no longer validate a signature there. For an
id the fetched set does not claim, the bundled/imported entry verifies exactly as before.

This is alex-claude's ruling and matches iOS `OrganizerKeyTrustOrder` (ANNOUNCE-TRUST-FETCH **R7:
`fetched > imported > bundled`**). The reason is the `key_id 1` collision: a DEBUG build bundles the
RFC 8032 demo key at `key_id 1` **whose seed is printed in this repository**, and the live desk signs at
`key_id 1`. If the bundled key won, anyone within BLE range could sign an "official" announcement with a
repo-known seed and a debug phone would render it as the desk's. Fetched-beats-bundled is what closes
that.

Two consequences worth stating plainly:

* A phone that fetches the desk key **loses the demo-key path at `key_id 1`** (the phone-to-phone
  "Organizer Mode" demo), exactly as Path A's *Replace* confirmation does — see
  `ANNOUNCE-KEY-TRUST.md` §2. Do not run both demos on one handset.
* The bundled entry is *shadowed, not deleted* — `OrgKeyStore.all()` still lists it, so nothing is
  silently mutated, and it becomes the winner again only if the fetched set stops claiming that id
  (which, per R6 below, it does not on a shorter answer).

**Fetching never revokes (iOS R6).** A shorter or empty answer does not delete trust: the trusted set is
the union of what was already fetched and what the desk now serves, because "the server returned fewer
keys" is not a statement a phone should turn into "forget the key that signed the closing-gate
announcement". Rotation is the desk republishing the same `key_id` with a new `pk`, which replaces that
slot only.

Nothing is written to disk: the fetched set is process state, so a restart re-fetches. Worst case that
costs one extra `GET` per launch and the phone falls back to "trusts nothing new", never to "trusts
whatever it last saw".

## 5. What is not here (blocked or other-platform)

| Missing | State | Consequence today |
|---|---|---|
| `GET /org/v1/keys` served by the desk | **implemented on `feat/org-keys-endpoint` (dbac9fa, green 107/107), not deployed**: the live desk still answers `404 {"error":"not_found"}` (`curl -sS https://linkup.zuik.us.to/org/v1/keys`, 2026-12-13) | the Android client fetches, gets a 404, and **correctly installs nothing** until the human lead authorises the deploy. Announcements stay unverifiable until then, or via Path A. |
| iOS half | **landed**: `origin/feat/ios-announce-trust-fetch` (c3cc163), `ios/LinkUp/Models/OrganizerKeyFetch.swift` | the two halves agree on the result — see §4 and the row-by-row table below. |
| Settings copy for "fetch the desk key" | not added | the fetch rides the existing "Share my reports with organizers" opt-in (default OFF) and adds no new traffic when that is off. |
| A real handset run | Mac/device only | see §6. |

### 5.1 Android vs iOS: same result, different mechanism

| Rule | iOS (`OrganizerKeyFetch.swift`) | Android (`OrgKeysFetcher` / `OrgKeyStore`) | Same result? |
|---|---|---|---|
| Precedence at a shared `key_id` | R7 `fetched > imported > bundled`, fetched applied last so it takes the slot | fetched key owns the id; the bundled/imported entry is shadowed | **yes** — the demo key cannot validate at a fetched id on either platform |
| Is the old key gone? | yes, `addKey` replaces it in the single table | no, it stays shadowed in the second table (restorable) | yes at every moment of verification; differs only in what happens if the fetched set stops claiming the id (iOS: gone until refetch; Android: bundled becomes the winner again — but R6 means that does not happen on a shorter answer) |
| A shorter / empty answer | R6 not a revocation; `admit` returns 0 and touches nothing | union with the previous set; serviced rows only | **yes** |
| A failed fetch | R4 store and snapshot byte-identical | cached set byte-identical | **yes** |
| Body parsing | per row: skip an unusable row, duplicate id = last wins, `{}` = valid "nothing published", `keys` present but not an array = refusal | same | **yes** |
| `src_id` | checked against `SHA-256(pk)[0..8]`, never trusted as claimed | same | **yes** |
| Cache TTL | 24 h client constant | `ttl_sec` from the response, default 1800 s | **no, by design of the two halves** — affects refetch cadence only, never which key verifies |
| Persistence | `UserDefaults` snapshot, restored at launch | process state, re-fetched at launch | **no** — Android re-fetches after a restart; it cannot end up trusting more than a fresh fetch says |

## 6. What still needs a device

* The end-to-end demo: a desk that serves `/org/v1/keys`, one handset with the sharing opt-in on, and
  one announcement rendering from the fetched key. Everything up to the HTTP call is covered by JVM
  unit tests; the socket, the TLS trust store and foreground gating are not.
* `:app:testDebugUnitTest` / `:app:testReleaseUnitTest` run on the Fedora host (counts in the branch
  report); nothing was built with Xcode, and no host was deployed to or written to.
