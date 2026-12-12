# LinkUp Organizer Desk prototype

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
- A future real integration would replace `organizer-web/mock-service.js` with an authorized aggregate-report adapter and replace `createMockGateway()` in `organizer-web/domain.js` with a reviewed service/gateway client. The gateway must validate organizer authorization, preserve the current signed BCAST protocol and public key policy, and deliver through an existing authorized LinkUp device/gateway. Do not send announcements directly from this browser prototype.
- Local storage is a convenience for the demo only; it is not a shared or durable organizer record.
