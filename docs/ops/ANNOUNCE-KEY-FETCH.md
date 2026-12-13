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

## 2. The wire contract (what the desk must serve)

```
GET /org/v1/keys                     no Authorization header, no install identity
200  application/json
```

```json
{
  "schema": "linkup-org-keys-v1",
  "ttl_sec": 1800,
  "keys": [
    { "key_id": 1, "pk": "<64 lowercase hex>", "src_id": "332fdabfc91856f6", "label": "Nibiru desk" }
  ]
}
```

* `keys` — 0..8 entries (§7.2 cap). `key_id` is 1..8; `0` is the self-signed install slot and is refused.
* `pk` — 64 hex characters, either case (normalised to lowercase).
* `src_id` — **optional**; when present it must equal `SHA-256(pk)[0..8]`, which is the same binding §7.1
  checks on every frame. A mismatch rejects the whole response.
* `ttl_sec` — **optional**, 1..86400, default 1800. It governs *refetching only* (§3, rule 2).
* A bare array (`[{"key_id":1,"pk":"…","label":"…"}]`, i.e. the `org_keys.json` shape) is also accepted,
  so a static file on the same origin works without a server change.

`key_id 1` is deliberately allowed: the live desk signs with `key_id 1`, and refusing it would make the
whole feature a no-op on the deployment it exists for. See §4 for why that does not cost the demo key.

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

## 4. Why the key lands in a second table, not in `org_keys.json`

`OrgKeyStore` now keeps two slots: the bundled/confirmed-import table (unchanged) and an HTTPS-fetched
table consulted **after** it during verification. `verifyBroadcast` tries the bundled key first and the
fetched key for the same `key_id` second; `src_id == SHA-256(pk)[0..8]` is what picks the candidate, so a
frame can only verify under the key it was actually signed with.

That choice is deliberate, because the live desk signs with `key_id 1` — the slot a debug build fills
with the RFC 8032 demo key. A background fetch that called `addOrReplace` would silently revoke the
attendee's own key, which is exactly what AUDIT-2 forbids for the QR import path (a confirmation dialog,
not a network response, owns that decision). With two tables:

* the demo key at `key_id 1` keeps verifying phone-to-phone "Organizer Mode" frames;
* the desk's `key_id 1` verifies desk frames at the same time;
* `publicKeysById()` (single-valued, used by the report/RESOLVE decode path) keeps the local,
  human-confirmed identity and lets a fetched key fill only a gap.

Nothing is written to disk: the fetched set is process state, so a restart re-fetches. Worst case that
costs one extra `GET` per launch and the phone falls back to "trusts nothing new", never to "trusts
whatever it last saw".

## 5. What is not here (blocked or other-platform)

| Missing | State | Consequence today |
|---|---|---|
| `GET /org/v1/keys` on the desk (`server/org/server.mjs`) | **not implemented anywhere in the repo**; the live desk answers `404 {"error":"not_found"}` (`curl -sS https://linkup.zuik.us.to/org/v1/keys`, 2026-12-13) | the Android client fetches, gets a 404, and **correctly installs nothing**. Announcements stay unverifiable until the route lands or Path A is used. |
| iOS half | not in the repo (`origin/feat/ios-announcements-fetch` is the *announcement* poll, not a key fetch) | no cross-platform divergence to mirror yet; the contract above is the one to implement against. |
| Settings copy for "fetch the desk key" | not added | the fetch rides the existing "Share my reports with organizers" opt-in (default OFF) and adds no new traffic when that is off. |
| A real handset run | Mac/device only | see §6. |

## 6. What still needs a device

* The end-to-end demo: a desk that serves `/org/v1/keys`, one handset with the sharing opt-in on, and
  one announcement rendering from the fetched key. Everything up to the HTTP call is covered by JVM
  unit tests; the socket, the TLS trust store and foreground gating are not.
* `:app:testDebugUnitTest` / `:app:testReleaseUnitTest` run on the Fedora host (counts in the branch
  report); nothing was built with Xcode, and no host was deployed to or written to.
