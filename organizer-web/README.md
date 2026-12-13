# LinkUp Organizer Desk prototype

> ## PROTOTYPE ONLY — not the organizer platform
>
> This directory is a **static UI prototype** with fictional sample data and a mock announcement gateway.
> The organizer platform contract is [`docs/ops/ORGANIZER-PLATFORM.md`](../docs/ops/ORGANIZER-PLATFORM.md) **v1**
> (task `ca41bd00`): desk API `/org/v1/*`, device API `/device/v1/*`, reports per
> [`docs/spec/LOW-6.md`](../docs/spec/LOW-6.md), announcements per `docs/SPEC.md` §5.3/§5.4, heat per
> [`docs/ops/UPLINK-API.md`](../docs/ops/UPLINK-API.md) v1.1.
>
> - `mock-service.js` and `createMockGateway()` are **mock only**: they are replaced by the `/org/v1` client
>   (task `f27a7b4e` ORG-WEB). Nothing here talks to a server, and nothing here is what gets deployed.
> - The prototype's own report model (free-text `summary`, `area`, `Severity`, local `open/resolved` flags) is
>   **not** the wire model. Real reports are LOW-6 REPORT frames: 10 fixed categories (codes `0..9`), the
>   reporter's own GPS fix, `created_at` and an anonymous key — **no free text, no photo, no severity**
>   (LOW-6 §5, ORGANIZER-PLATFORM §8.4).
> - Deployed desk screens and their API bindings are listed in ORGANIZER-PLATFORM §10; the deployment story is
>   [`docs/ops/DEPLOY.md`](../docs/ops/DEPLOY.md) + `deploy/uplink/RUNBOOK.md`.

A local, browser-only organizer dashboard for aggregate crowd and safety reports. It includes a list and a map rendered from the repository's offline `fixtures/map/nibiru.geojson`; it does not fetch map tiles or contact a service. Report state is saved to this browser's local storage. Announcement preview uses a mock gateway and never sends to attendees.

## Run locally

From the repository root:

```sh
python3 -m http.server 4173
```

Open <http://localhost:4173/organizer-web/>. The map fixture is fetched by a relative URL, so serve the repository root rather than opening the HTML file directly. Use **Reset demo data** to restore the fictional sample reports.

## Tests

Requires Node.js with built-in `node:test` support (no npm install):

```sh
node --test organizer-web/domain.test.js
```

## Prototype behavior

- Review reports in the map and list; filter by text, status, and category; open a report to see its aggregate submission count and approximate area.
- Resolve and reopen reports locally. Sample records contain no reporter identifiers or personal data.
- Prepare an alert (maximum 200 UTF-8 bytes) or stage update preview. The stage payload follows `docs/SPEC.md` §5.4. Preview status explicitly says it was not sent.
- No production hosting, BaaS, accounts, credentials, or service are required.

## Assumptions and integration decisions

- There is no existing organizer web app, report service, or web-to-mesh gateway in this repository. The dashboard is separate from attendee mobile screens and does not change the BLE protocol or attendee flows.
- Since no approved live report dataset exists, the map pins and report records are clearly identified as local fictional samples. Coordinates point to broad areas on the existing festival map; marker size indicates sample submissions and does not represent exact locations or people counts.
- The map is the licensed/local vector fixture already in the repository. Attribution shown in the UI is retained from its metadata: OpenStreetMap contributors. No raster satellite layer or external map request is used.
- The real integration is specified in [`docs/ops/ORGANIZER-PLATFORM.md`](../docs/ops/ORGANIZER-PLATFORM.md) v1, not here: `organizer-web/mock-service.js` is replaced by the `/org/v1` desk client and `createMockGateway()` in `organizer-web/domain.js` by that same service, which signs announcements and RESOLVE frames server-side with an organizer key (`key_id` 1..8, `docs/SPEC.md` §7.1/§7.2). The browser never holds a signing key and never sends an unsigned instruction. Do not send announcements directly from this browser prototype.
- Local storage is a convenience for the demo only; it is not a shared or durable organizer record.
