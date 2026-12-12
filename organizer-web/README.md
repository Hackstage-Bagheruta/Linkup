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
node --test organizer-web/domain.test.js organizer-web/embeddings.test.js
```

## Embeddings (semantic search foundation)

`organizer-web/embeddings.js` is a local-only provider layer. No UI is wired to
it yet, and it performs no network I/O; the neural model is supplied by the
caller through a `loader()` so a bundled or cached build can be used.

```js
import { createModelEmbeddingProvider, createReportSearch } from "./embeddings.js";

const provider = createModelEmbeddingProvider({
  reports,
  loader: async () => {
    // Import a local Transformers.js/ONNX pipeline and adapt it:
    // return { embed: async (texts) => Float32Array[] };
  },
});
const search = createReportSearch({ provider, reports });
await search.warm();
const hits = await search.search("crowd packed near the stage", 5);
// [{ id, score, backend: "embedding" | "keyword" }, ...]
```

Providers:

- `createHashedEmbeddingProvider({ reports, dim })` — deterministic, offline
  fallback: word + char n-gram TF-IDF hashed into 384 dimensions, L2-normalized,
  cosine-ranked. No downloads, no dependencies. It handles spelling/morphology,
  not synonymy.
- `createModelEmbeddingProvider({ loader, modelId, reports })` — lazy neural
  provider. `available` is false until `load()`/`embed()` succeeds; `loadMs`
  records load time. If the loader or inference fails, `embed()` returns the
  hashed vectors and `fallbackReason` explains why.
- `createReportSearch({ provider, reports })` — exposes `search(query, k)`
  returning `{ id, score, backend }`, plus `warm()`, `mode` (`"embedding"` or
  `"keyword"`), `model`, `buildMs`, and `fallbackReason`. If embeddings are
  unavailable, search returns BM25 keyword hits with `backend: "keyword"`.
  Callers should intersect results with the existing status/category filters in
  `domain.js`; this layer does not replace them.

Recommended model: **`Xenova/all-MiniLM-L6-v2`**, Apache-2.0, 384 dimensions,
**23.0 MB** quantized ONNX plus a ~0.7 MB tokenizer, run through
`@xenova/transformers` 2.17.2 (Transformers.js/ONNX Runtime). The model must be
bundled or cached locally; `embeddings.js` never downloads it. License and
provenance details are in [`docs/EMBEDDINGS.md`](../docs/EMBEDDINGS.md).

Measured locally (Node 24.18, Windows + WSL2, 28-report fixture corpus, 19
labelled queries, k=3, warm process):

| Provider | recall@3 | MRR | Fit / model load | Index build | Query p50 | Peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Keyword BM25 (reference) | 0.5877 | 0.6842 | — | — | — | — |
| Hashed n-gram, 384-d | 0.5965 | 0.6491 | 7.5 ms fit | 8.5 ms | 0.051 ms | 45.4 MiB |
| MiniLM-L6-v2, quantized | 0.8333 | 0.9386 | 377 ms load | 521 ms (incl. load) | 2.32 ms | 187.5 MiB |

The corpus is small and synthetic, so treat these as indicative. The hashed
provider is a deterministic fallback; the neural model is the recommended
semantic path. Memory numbers include the Node/ONNX runtime.

Reproduce with:

```sh
node organizer-web/embeddings.bench.mjs
node organizer-web/embeddings.bench.mjs --neural   # uses experiments/embeddings/.cache
```

The `--neural` run reads the research cache under
`experiments/embeddings/.cache/` (gitignored) and disables remote model
downloads. If the cache is absent it prints `SKIP neural` and exits 0.

Privacy: only organizer-authored aggregate text (category, area, summary) is
embedded. No reporter identity, private conversation, or exact location is sent
anywhere; vectors and model files stay local. Do not sync the vector index or
send it over BLE.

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
