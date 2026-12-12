# Deploying the LinkUp uplink backend (operator summary)

Contract: [`docs/ops/UPLINK-API.md`](UPLINK-API.md) **v1** (frozen, approved 2026-12-13 by the human lead).
Canonical host: **`https://linkup.zuik.us.to`**. `uplink.zuik.us.to` is retired (`NXDOMAIN`).

This page is the short summary for a human operator. The procedure itself is
**`deploy/uplink/RUNBOOK.md`** (deployment deliverable — it lands with the deployment change, not with this
docs-only one); if that file is not in your checkout, take the deployed revision's copy.

## What gets deployed

`server/heatmap/server.mjs` (HEAT-1 reference server, zero dependencies, RAM-only state) behind a vhost for
`linkup.zuik.us.to`, with:

- Full (strict) origin TLS for `linkup.zuik.us.to` and a reverse-proxy route to the Node process;
- `HEAT_SIGNING_SEED_HEX` and `HEAT_ORGANIZER_TOKEN` injected from an external secret store (never committed);
- `HEAT_SIGNING_KEY_ID` matching the public key provisioned in `ios/LinkUp/Resources/org_keys.json` and
  `android/app/src/main/assets/org_keys.json` (both are `[]` today — the server refuses to start without a
  matching `key_id`, so `/heatmap` cannot be verified until this is done);
- a listening host/port that is reachable only through the vhost (`HEAT_HOST`/`HEAT_PORT`, default `127.0.0.1:8787`).

## Where the install happens — and where it does not

**The Proxmox install is an operator action, performed on the host.** The development workstation that produced
this contract has **no network route** to the Proxmox host (it is on a hotspot, `172.20.10.0/28`, and must not be
pointed at `192.168.100.x`). Nothing in this repository deploys, restarts or reconfigures that host from a
workstation; the artifacts and the runbook are the deliverable, and a human runs them.

## Verify after the install (through Cloudflare, from the public internet)

```bash
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/health      # expect 200
curl -sS https://linkup.zuik.us.to/health                                       # {"ok":true,"zone_count":32,"key_id":1,"reemit_sec":90}
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/heatmap     # expect 200
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/api/health  # expect 404 (never an endpoint)
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/organizer   # expect 404/405 for GET; POST needs the bearer token
```

Also confirmed at install time:

- `Cache-Control: no-store` on JSON responses, CORS headers as frozen in the contract §3;
- a client source address that the origin can still see (proxy must preserve it, or the `/loc` 120 req/min and the
  IP-prefix Sybil rules collapse — see contract §13.5);
- `/health` still answering after a restart, with mailboxes/aggregates/overrides empty by design (RAM only).

## Organizer platform (desk + device sync) — same origin, separate routes

The organizer platform spec is [`docs/ops/ORGANIZER-PLATFORM.md`](ORGANIZER-PLATFORM.md) **v1**. Deployment
notes, all of which are **operator actions, not repository steps**:

- **Same host, same origin.** The desk UI is static files (`/opt/linkup-uplink/site`, served by the vhost) and
  calls the desk API under **`/org/v1/*`** on `https://linkup.zuik.us.to`; phones call **`/device/v1/*`** on the
  same host. Keep the desk same-origin so `/org/v1` needs no CORS allow-list.
- **New secrets, same env file.** Announcements and RESOLVE frames are signed server-side with an organizer key
  (`key_id` 1..8, `docs/SPEC.md` §7.1/§7.2), and `/org/v1` needs a desk session secret. Both belong in
  `/etc/linkup-uplink/uplink.env` (`root:root 0600`) next to `HEAT_SIGNING_SEED_HEX` / `HEAT_ORGANIZER_TOKEN`.
  The browser never holds a signing key.
- **The organizer public key must be in every phone build.** Whatever `key_id` the deployment signs with has to
  be present in `ios/LinkUp/Resources/org_keys.json` and `android/app/src/main/assets/org_keys.json`, or phones
  drop every announcement/RESOLVE frame; `install.sh` rewrites the loopback copy with the derived public key.
- **Reports are LOW-6**, not a new endpoint family: `POST /device/v1/frames` and
  `GET /device/v1/reports/active` implement `docs/spec/LOW-6.md` §6 verbatim (task `4bbac11d`
  ORG-REPORTS-SYNC). Report state is RAM + one JSON file; admissions and rate limits are LOW-6 §4 (3 reports /
  600 s / device, 1 vote per report).
- **Do not deploy the prototype.** `organizer-web/mock-service.js` is a browser mock with fictional data; it is
  not a service and must never be exposed as one (see `organizer-web/README.md`).
- **Nothing here enables the apps.** Device sync stays off until the client change lands, same rule as the uplink
  (next section).

## After the install — still not "enabled"

Deployment does **not** enable sync in the apps. `NetLoc.netLocEnabled`, `LinkUpNetLocBaseURL` (iOS) and
`NetLocClient.Config` (Android) stay off/empty, and HEAT sync stays off, until (a) the install above is verified,
(b) organizer/server public keys are provisioned, and (c) device attestation (App Attest / Play Integrity) is
decided for `POST /crowd`. That client change is reviewed separately (contract §11, §13).

## Rollback

Stop the Node process and remove the vhost: the API is stateless (RAM only), so there is nothing to restore. Every
client then sees `404`/transport errors and must degrade to BLE-only behaviour, which is the shipped default.
