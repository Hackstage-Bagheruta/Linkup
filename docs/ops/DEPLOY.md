# Deploying the LinkUp uplink backend (operator summary)

Contract: [`docs/ops/UPLINK-API.md`](UPLINK-API.md) **v1.1** (frozen v1 approved 2026-12-13 by the human lead;
v1.1 reconciles it with the hardened server, no wire change).
Canonical host: **`https://linkup.zuik.us.to`**. `uplink.zuik.us.to` is retired (resolves to no address).

This page is the short summary for a human operator. The procedure itself — preflight, secrets, TLS, nginx,
verification, day-2, rollback — is **`deploy/uplink/RUNBOOK.md`** (§0–§9), shipped with the deployment kit
(`deploy/uplink/install.sh`, `linkup-uplink.conf`, `cloudflare-ips.conf`, `linkup-uplink.service`,
`linkup-uplink.env.example`).

## What gets deployed

`server/heatmap/server.mjs` (HEAT-1 reference server, zero dependencies, RAM-only state) behind a vhost for
`linkup.zuik.us.to`, with:

- Full (strict) origin TLS for `linkup.zuik.us.to` and a reverse-proxy route to the Node process;
- `HEAT_SIGNING_SEED_HEX` and `HEAT_ORGANIZER_TOKEN` from `/etc/linkup-uplink/uplink.env` (root:root `0600`,
  outside the repo; `install.sh` refuses to run if it is missing, still holds `REPLACE_WITH…`, or is
  group/other-readable);
- `HEAT_SIGNING_KEY_ID` matching the public key in `org_keys.json`. Both app copies are `[]` today, so `install.sh`
  derives the public key from `HEAT_SIGNING_SEED_HEX` and writes `/opt/linkup-uplink/ios/LinkUp/Resources/org_keys.json`
  — the app builds must then trust that `key_id` or they drop every `/heatmap` frame (contract §13.3);
- a listening host/port reachable only through the vhost (`HEAT_HOST`/`HEAT_PORT`, default `127.0.0.1:8787`);
- `CF-Connecting-IP: $remote_addr` set by the vhost **from a real-IP module restricted to Cloudflare ranges**
  (`cloudflare-ips.conf`), with client `X-Forwarded-For`/`X-Real-IP` stripped — otherwise the `/loc` rate limit
  and the IP-prefix Sybil rules collapse onto the proxy address (contract §13.5). `HEAT_TRUSTED_PROXIES` stays at
  the proxy hop (`127.0.0.1,::1`), never `*`;
- edge pacing in nginx in front of the origin limits: `/loc/` `120r/m burst=60`, `/health|/heatmap|/crowd`
  `60r/m burst=30`, and `access_log off` on `/loc/` (the mailbox id is in the path).
- `POST /organizer` is **not** published through the vhost (`return 404`); overrides go through the SSH tunnel in
  `RUNBOOK.md` §5.

## Where the install happens — and where it does not

**The Proxmox install is an operator action, performed on the host.** The development workstation that produced
this contract has **no network route** to the Proxmox host (it is on a hotspot, `172.20.10.0/28`, and must not be
pointed at `192.168.100.x`). Nothing in this repository deploys, restarts or reconfigures that host from a
workstation; the artifacts and the runbook are the deliverable, and a human runs them.

## Verify after the install (through Cloudflare, from the public internet)

```bash
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/health      # expect 200
curl -sS https://linkup.zuik.us.to/health   # {"ok":true,"service":"linkup-uplink","zone_count":32,"key_id":1,"reemit_sec":90}
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/           # expect 200 (static organizer desk)
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/heatmap     # expect 200
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/api/health  # expect 404 (never an endpoint)
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/organizer   # expect 404 (not published by the vhost)
```

Also confirmed at install time:

- `Cache-Control: no-store` on JSON responses, CORS headers as frozen in the contract §3;
- a client source address that the origin can still see (proxy must preserve it, or the `/loc` 120 req/min and the
  IP-prefix Sybil rules collapse — see contract §13.5);
- `/health` still answering after a restart, with mailboxes/aggregates/overrides empty by design (RAM only).

## After the install — the URL is already in the apps; consent is not

The install does not flip a build flag. Both apps already ship the frozen host as of `main @ cd06f57` — iOS
`LINKUP_CLOUD_BASE_URL` → Info.plist `LinkUpNetLocBaseURL` (`ios/project.yml`), Android
`BuildConfig.UPLINK_BASE_URL` (`android/app/build.gradle.kts`, default `https://linkup.zuik.us.to`) read through
`UplinkConfig` — so there is nothing left to "enable" in the binary. What gates traffic is **consent**:
`CloudBackend.netLocEnabled(shareLocationNearby:netLocationOptIn:baseURL:)` and
`CloudBackend.crowdSyncEnabled(shareCrowdData:isConfigured:)` on iOS (`ios/LinkUp/Services/CloudBackend.swift`,
switches in `ios/LinkUp/Views/SettingsView.swift`), and `UplinkOptIn.isNetLocationEnabled` /
`UplinkOptIn.isCrowdSharingEnabled` on Android — every one of them **default OFF**.

**Privacy consequence:** after this install a user who has never touched Settings still uploads nothing; the app only
starts talking to `linkup.zuik.us.to` once that user turns on "Share crowd data" or "Friend location over internet".

Two things are still required before an opted-in user gets useful data, and neither is part of this install:

1. organizer/server public keys provisioned into both `org_keys.json` files — until then a Release build drops every
   `/heatmap` frame as an unknown `key_id` (contract §13.3);
2. the device-attestation decision for `POST /crowd` (contract §13.1).

Setting `UPLINK_BASE_URL`/`LINKUP_CLOUD_BASE_URL` to a different host remains a build-config change, reviewed
separately (contract §11).

## Rollback

Stop the Node process and remove the vhost: the API is stateless (RAM only), so there is nothing to restore. Every
client then sees `404`/transport errors and must degrade to BLE-only behaviour, which is exactly what a user with
both privacy switches OFF experiences — an opted-in user temporarily loses the cloud extras and nothing else.
