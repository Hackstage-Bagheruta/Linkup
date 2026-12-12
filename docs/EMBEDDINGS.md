# Text embeddings for organizer reports — research & offline prototype

Status: research spike, **not implemented in the product**. No dashboard, mobile,
or BLE protocol code is changed by this document. The BLE v1 scope cut
"no on-device ML" still stands for the phone apps; this evaluates a local
feature for the **desktop organizer dashboard** only.

- Prototype: [`experiments/embeddings/`](../experiments/embeddings/README.md)
- Corpus: 28 synthetic aggregate reports, 19 paraphrased queries (k = 3)
- Run: `node experiments/embeddings/bench.mjs && node experiments/embeddings/test.mjs`
- Optional neural run: `node experiments/embeddings/minilm.mjs`

Labels used below:

- **[MEASURED-HERE]** — produced by the scripts in this repository on
  2026-12-12, Node 24.18, Windows 11 + WSL2 Ubuntu, one machine.
- **[QUOTED]** — taken from model cards / library documentation, not re-measured
  here. Treat as approximate; verify before committing to a dependency.

---

## 1. TL;DR

- A **keyword baseline** (BM25 + pseudo-relevance feedback) reaches
  **recall@3 = 0.6053, MRR = 0.6316** on the paraphrase set.
- A **hashed char/word n-gram TF-IDF embedding** (what you can build with zero
  dependencies) reaches **0.6316 / 0.7018**. It helps with spelling variants and
  morphology (`wheel chair` → `wheelchair`), but it is **not semantic**: it
  fails on `throng` → `crowd`, `storm` → `rain/lightning`, and `get inside` →
  `queue`. The gain is small (+0.026 recall) and not worth shipping on its own.
- A real sentence model, **`Xenova/all-MiniLM-L6-v2` quantized (384-d)** via
  Transformers.js, reaches **recall@3 = 0.8070, MRR = 0.9649**, with
  **~3.1 ms/query**, **~174 MiB peak RSS**, and a **23.0 MB** model
  **[MEASURED-HERE]**. This is the only option tested here that behaves like
  semantic search.
- **Recommendation:** bundle the quantized MiniLM ONNX model (~23 MB) with the
  desktop dashboard, lazy-load it, keep BM25 as the always-available fallback,
  and do not ship the hashed n-gram embedder as the primary path. Details in
  §7; interface in §8.

---

## 2. Problem and scope

Organizers receive many short, free-text aggregate reports ("crowd density at
the north gate…", "exit 4 is locked…"). They need to find related reports and
group incidents without remembering exact wording. Keyword search fails when a
query uses a different word for the same situation.

In scope:

- Compare practical **offline / on-device** text-embedding options.
- Measure a keyword baseline against a dependency-free embedding baseline on a
  fixed, synthetic corpus.
- Optionally measure a real neural model locally.
- Recommend one option and sketch a minimal interface.

Out of scope / deliberately not done:

- No dashboard UI, no database migration, no indexing service.
- No mobile app changes, no BLE wire-format changes, no protocol impact.
- No cloud embedding API, no telemetry, no network at runtime.
- No private conversations or user chat: only organizer-authored aggregate
  reports, which contain no personal data in the fixtures.

---

## 3. Options considered

All rows are **local-only**: text never leaves the machine. "Offline" below
means the model and weights are bundled/cached, not fetched at query time.

| Option | Params / dim | Model footprint | License | Query latency | Runtime memory | Platforms | Offline / privacy | Evidence |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Hashed char/word n-gram TF-IDF (this repo) | 0 / 512 | 0 B model; ~2 KB per report (56 KiB total) | repo code (MIT-compatible) | **0.17 ms p50** | +2.6 MiB heap | any JS runtime | Fully offline by construction; no model files | **[MEASURED-HERE]** |
| all-MiniLM-L6-v2, quantized ONNX | 22.7 M / 384 | **23.0 MB** ONNX + 0.7 MB tokenizer | Apache-2.0 | **3.1 ms p50**, 4.5 ms p95 | **174 MiB peak RSS** | Node, Electron, browsers via Transformers.js (WASM; WebGPU optional) | Bundle model; no network at runtime | **[MEASURED-HERE]** (size, latency, memory, quality); params/license **[QUOTED]** |
| all-MiniLM-L6-v2, fp32 | 22.7 M / 384 | ~90 MB | Apache-2.0 | ~same compute, more I/O | higher | same | same | **[QUOTED]** |
| BAAI bge-small-en-v1.5 | 33 M / 384 | ~33 MB int8 (derived from 33 M params) | MIT | expect roughly 1.5–3× MiniLM | expect ~200 MB class | Transformers.js / ONNX Runtime | Bundle model; 512-token context; needs query instruction | **[QUOTED]** |
| intfloat e5-small-v2 | 33 M / 384 | ~33 MB int8 (derived) | MIT | expected similar to bge-small | expected ~200 MB class | Transformers.js / ONNX Runtime | Bundle model; requires `query:` / `passage:` prefixes | **[QUOTED]** |
| Universal Sentence Encoder lite (TFJS) | — / 512 | roughly 5–10 MB (verify on model card) | Apache-2.0 | older TFJS path; not measured | not measured | Browser TFJS (WebGL/WASM), Node less common | Bundle model; English-focused | **[QUOTED]**, approximate |
| Transformers.js runtime | — | npm install here: 289 MB `node_modules`; browser bundle is much smaller **[QUOTED]** | Apache-2.0 | depends on backend | ONNX Runtime WASM heap dominates | Browser, Node, Electron | Runtime is offline; only model download is remote unless bundled | mixed: install size **[MEASURED-HERE]**, browser size **[QUOTED]** |
| ONNX Runtime Web (WASM/WebGPU) | — | WASM runtime, tens of MB installed | MIT | backend-dependent | hundreds of MB possible with model | Browser/Electron | Fully local once assets are shipped | **[QUOTED]** |

Notes:

- "Model footprint" is the downloaded/bundled artifact. For MiniLM the measured
  quantized file is 22,972,370 bytes plus a 712 KB tokenizer.
- Parameter counts and licenses for bge/e5/MiniLM are from their model cards.
  The int8 sizes for bge/e5 are estimates from parameter count, not downloads.
- Node's baseline RSS in this experiment was ~43 MB before any index; peak RSS
  includes the Node/WASM runtime, not just model weights.
- Universal Sentence Encoder lite is listed because it is a common
  browser-friendly option, but its size and quality should be re-verified
  before relying on the approximate numbers above.

### Battery / resource implications

- **[MEASURED-HERE]** MiniLM query embedding costs ~3 ms of CPU per query and
  ~6 ms per report during warm-up. A dashboard session with 100 searches costs
  well under a second of CPU; the cost is dominated by model load (~0.5 s warm,
  4.4 s including first-run download) and the ~174 MiB resident runtime.
- Model residency, not per-query compute, is the battery/memory concern on
  low-end devices. On phones, expect several times slower inference and real
  memory pressure; the v1 phone apps deliberately have no on-device ML, so this
  stays a desktop-dashboard decision.
- Avoid background re-embedding loops: embed once when a report is created or
  edited, persist the vector, and lazily warm the model when the dashboard's
  search panel first opens. Cap WASM threads if thermals matter.
- The hashed baseline is effectively free (~19 ms to index all 28 reports,
  ~0.17 ms/query) and is suitable as an instant fallback, not as the semantic
  engine.

---

## 4. Experiment

### 4.1 Corpus and queries

- `fixtures/reports.json`: 28 fictional aggregate reports across crowd,
  queue, blocked exit, medical, lost person, weather, accessibility, and
  obstruction categories. No names, contact details, or private messages.
- `fixtures/queries.json`: 19 queries with expected report ids. Several are
  deliberately paraphrased to avoid the reports' vocabulary, e.g.
  - `nowhere to walk because of the throng` → crowd-density reports
  - `how long until I can get inside` → entry queue reports
  - `storm coming in` → rain/lightning/wind reports
  - `wheel chair route obstructed` → wheelchair ramp report (spelling variant)
  - `wasps stinging visitors` → wasp-sting report (morphology)
- Metrics at k = 3:
  - **recall@3** = mean fraction of expected ids present in the top 3.
  - **MRR** = mean reciprocal rank of the first relevant result.

The query set is intentionally paraphrase-heavy and is **not** a production
sample; see §6.

### 4.2 Systems compared

1. **Keyword baseline** — tokenization (lowercase, stopwords, light suffix
   stripping), BM25 (k1 = 1.2, b = 0.75), plus pseudo-relevance feedback:
   re-score with up to 4 frequent new terms mined from the initial top 3,
   weighted 0.5. Plain BM25 is reported separately.
2. **Hashed n-gram embedding** — word unigrams, word bigrams, padded char 3–5
   grams, and compact whole-text 4-grams; sublinear TF × corpus IDF; signed
   feature hashing into 512 dimensions; L2-normalized; cosine similarity.
3. **MiniLM (optional)** — `Xenova/all-MiniLM-L6-v2`, quantized ONNX through
   `@xenova/transformers@2.17.2`; mean pooling, L2 normalization; cosine.

### 4.3 Measured quality

| Backend | recall@3 | MRR | Δ recall vs baseline | Δ MRR vs baseline |
| --- | ---: | ---: | ---: | ---: |
| Keyword: BM25 only | 0.5877 | 0.6754 | — | — |
| **Keyword baseline: BM25 + PRF** | **0.6053** | **0.6316** | — | — |
| Hashed n-gram TF-IDF (512-d) | 0.6316 | 0.7018 | **+0.0263** | **+0.0702** |
| **MiniLM-L6-v2 quantized (384-d)** | **0.8070** | **0.9649** | **+0.2017** | **+0.3333** |

All values **[MEASURED-HERE]** with the committed fixtures; the deterministic
rankings reproduce exactly (`bench_results.json` is checked by `test.mjs`).

Representative queries (top-3 ids; expected set in brackets):

| Query | Keyword baseline | Hashed n-gram | MiniLM |
| --- | --- | --- | --- |
| `nowhere to walk because of the throng` `[r01,r18,r23]` | no results (`r07`) | `r07,r22,r13` — fail | `r23,r01,r24` — 2/3 |
| `how long until I can get inside` `[r02,r21,r28]` | no results | `r07,r14,r12` — fail | `r02,r25,r11` — 1/3 |
| `storm coming in` `[r06,r14,r27]` | no results | `r04,r12,r08` — fail | `r06,r14,r10` — 2/3 |
| `wheel chair route obstructed` `[r08]` | no results | `r08,r20,r03` — hit | `r08,r07,r17` — hit |
| `wasps stinging visitors` `[r26]` | `r04,r26,r21` — rank 2 | `r04,r21,r03` — miss | `r26,r20,r12` — hit at 1 |
| `standing room only, being crushed` `[r10,r01,r23]` | `r25,r09` — fail | `r25,r23,r07` — 1/3 | `r25,r04,r23` — 1/3 |

The last row also illustrates annotation noise: the "quiet room" report (`r25`)
is a questionable top hit for a crushing-crowd query, and the expected set for
that query is broad. With 19 queries, one label changes recall@3 by ~0.02–0.05.

### 4.4 Measured latency and memory

**[MEASURED-HERE]**, warm process, 100 rounds × 19 queries per backend:

| Backend | Index/build | Query p50 | Query p95 | Peak RSS | Vector storage |
| --- | ---: | ---: | ---: | ---: | ---: |
| BM25 + PRF | 1.4 ms | 0.118 ms | 0.279 ms | 49.0 MiB (whole Node process) | 0 (inverted index) |
| Hashed n-gram (512-d) | 19.4 ms (28 docs) | 0.165 ms | 0.273 ms | 49.0 MiB | 56 KiB |
| MiniLM quantized (384-d) | 170–182 ms (28 docs, ~6.1–6.5 ms/doc); warm model load 508 ms | 3.1 ms | 4.5 ms | 171.7–173.9 MiB | 42 KiB (28 × 384 × 4 B) |

MiniLM first run (includes the 23 MB download): model load 4.36 s, peak RSS
248.6 MiB. Later runs with the model cached: 0.4–0.5 s load and ~174 MiB peak.
Microsecond values for the lexical baselines are noisy under Windows/WSL
scheduling; use them for order of magnitude, not as a benchmark win.

### 4.5 Determinism, fallback, offline proof

- `bench.mjs` uses only deterministic hashing, tokenization, sorting, and
  arithmetic; repeated runs produce identical rankings and metrics.
- `test.mjs` asserts:
  - keyword baseline returns the expected literal hits (`ambulance` → `r04`,
    `wheelchair ramp` → `r08`, `lost child` → `r05`);
  - embedding recall@3 beats BM25+PRF by at least 0.02 (actual +0.0263) and
    exceeds 0.6;
  - vectors are deterministic, L2-normalized (empty/tokenless text yields a
    zero vector), and document vectors match recomputation;
  - with embeddings disabled or the embedder factory throwing, search returns
    exactly the keyword results and reports a fallback reason;
  - the full pipeline runs with `fetch`, `net.Socket.connect`, `tls.connect`,
    and `dns.lookup` replaced by throwing stubs, and records **zero** network
    attempts.
- `bench_results.json` is committed as the recorded run; its deterministic
  metrics are checked against a fresh computation.

Latest test output (16 assertions, 0 failed) is reproduced in §9.

---

## 5. Why the dependency-free embedding is not enough

The hashed model is a **subword/lexical** model. It wins where query and report
share characters or morphemes:

- `wheel chair` matches `wheelchair` through char 4-grams;
- `wasps`/`wasp`, `stinging`/`stung` share enough character n-grams to help,
  though signed-hash collisions at 512 dimensions can still push the right
  report out of the top 3 (as the measured `q16` shows);
- `park the car` matches `parking`/`car park` through char n-grams.

It cannot bridge true synonymy (`throng`/`crowd`, `storm`/`lightning`,
`get inside`/`queue`) because those strings share no useful n-grams. The
MiniLM results confirm that the missing ingredient is learned semantics, not
more feature engineering on hashed n-grams. A dimension sweep (128–2048) on
this tiny corpus moved recall@3 between 0.43 and 0.64 with no stable pattern;
512 was selected as a small, power-of-two default, and the sweep itself is a
warning against over-tuning on 19 queries.

---

## 6. Limitations

- **Small, synthetic evaluation.** 28 reports / 19 queries, single annotator
  (the author), and some expected sets are broad. Confidence intervals are
  wide; do not treat 0.807 vs 0.605 as a precise production estimate.
- **Query distribution is adversarial by design.** Queries were written to
  include paraphrases; a production mix with more literal queries would shrink
  the semantic advantage.
- **English only.** MiniLM-L6-v2 is English-centric; multilingual organizer
  reports are not covered. Its max sequence length is 256 tokens; longer
  reports are truncated.
- **No domain fine-tuning.** No LinkUp-specific training or calibration. The
  model was used off the shelf, quantized.
- **One machine, one runtime.** Latency/memory were measured with Node 24 via
  Windows + WSL interop; browser/Electron, low-end laptops, and phones will
  differ. Peak RSS includes the runtime and model, not isolated weights.
- **No battery measurement.** Battery statements are qualitative, based on CPU
  time and residency.
- **Quantization trade-off not ablated.** The fp32 model was not measured; the
  quantized model may lose a small amount of accuracy **[QUOTED]**.
- **Vector privacy.** Embeddings are local, but stored vectors are not
  cryptographically protected and inversion attacks exist. Treat the local
  index as sensitive: do not sync it, do not send it over BLE, and keep it out
  of crash reports.
- **No production integration.** Caching, persistence, indexing lifecycle, and
  UI ranking are proposals, not implemented or load-tested.

---

## 7. Recommendation

**Ship `Xenova/all-MiniLM-L6-v2` (quantized ONNX, 384-d) as an optional,
locally bundled semantic index for the organizer dashboard, with BM25 as the
mandatory fallback.**

Rationale from the measurements:

- It is the only tested option with real paraphrase recall: **0.807 vs 0.605**
  for BM25+PRF and **0.632** for the hashed baseline.
- Its cost is acceptable for a desktop dashboard: **23 MB** of model assets,
  **~3 ms** per query, **~0.5 s** warm load, **~174 MiB** resident.
- It is Apache-2.0, runs fully locally through Transformers.js/ONNX, and needs
  no cloud provider or telemetry.

Implementation constraints:

1. **Bundle, don't download.** LinkUp demos run in airplane mode. Ship the
   quantized ONNX + tokenizer inside the dashboard build; the optional
   `minilm.mjs` download path is for research only.
2. **Lazy warm + precompute.** Warm on first search-panel open; embed each
   report once on create/edit and persist; never re-embed on every keystroke.
3. **Keyword fallback is not optional.** Before the model is ready, if it fails
   to load, or if inference throws, return BM25+PRF results and surface a
   non-blocking "basic search" state.
4. **Do not ship the hashed n-gram model as primary.** Its +0.026 recall is
   within annotation noise and it misleads on synonym queries.
5. **Keep it off the phones and out of the BLE protocol.** This is a desktop
   dashboard feature; v1's "no on-device ML" scope cut remains valid.
6. **Pin the model.** Record the Hugging Face revision/commit and a checksum in
   the app manifest; treat model changes as index migrations.

If the 23 MB / 174 MiB budget is unacceptable, the fallback is the existing
keyword search; bge-small/e5-small are not meaningfully smaller and USE-lite is
older and unmeasured here.

---

## 8. Proposed minimal interface

```ts
export type EmbeddingModelInfo = {
  id: string;          // e.g. "Xenova/all-MiniLM-L6-v2"
  version: string;     // library + model revision, e.g. "transformers.js@2.17.2; rev=<sha>"
  dim: number;         // 384
  quantized: boolean;
};

export type SearchHit = {
  id: string;                          // report id
  score: number;                       // cosine similarity, or BM25 score in fallback
  backend: "embedding" | "keyword";
};

export interface ReportSearch {
  readonly model: EmbeddingModelInfo | null;
  readonly mode: "embedding" | "keyword";
  readonly fallbackReason: string | null;

  /** L2-normalized embedding. Empty/tokenless text returns a zero vector. */
  embed(text: string): Promise<Float32Array>;

  /** Top-k related reports. Falls back to keyword results on any failure. */
  search(query: string, k?: number): Promise<SearchHit[]>;

  /** Optional: load model + precompute report vectors. */
  warm(): Promise<void>;
}
```

Contract details:

- **Model id/version:** `Xenova/all-MiniLM-L6-v2`, Transformers.js 2.17.2,
  quantized ONNX, 384 dimensions. Pin the HF revision and checksum; bump the
  version when the model or tokenizer changes.
- **Normalization:** L2-normalize document and query vectors at write time;
  cosine similarity is then a plain dot product. Empty text yields a zero
  vector and score 0, never `NaN`.
- **Caching:** report vectors keyed by `reportId + hash(text)` and model
  version, persisted locally (IndexedDB for the dashboard; memory in tests).
  Query vectors use a small LRU (e.g. 64 entries). Batch-embed on import;
  invalidate the whole index on model-version change.
- **Fallback:** keyword results when embeddings are disabled, the model is
  unavailable/not yet loaded, or inference throws. In this prototype,
  `createSearch({ enableEmbedding: false })` and an embedder factory that
  throws both return exactly the BM25+PRF results and set `fallbackReason`.
  There is no cloud fallback.
- **Input policy:** embed only organizer-authored aggregate report text. Never
  embed private chat, identities, or location traces; do not persist source
  text alongside vectors beyond what the dashboard already stores.
- **Failure behavior:** per-query try/catch around inference; one failure must
  not disable subsequent searches.

The prototype implements this shape in `createSearch()` in
`experiments/embeddings/bench.mjs` (`embed`, `search`, `model`, `mode`,
`fallbackReason`) with the hashed model; `minilm.mjs` exercises the same metric
path with the real model.

---

## 9. Reproduction and recorded output

```sh
node experiments/embeddings/bench.mjs
node experiments/embeddings/test.mjs
node experiments/embeddings/minilm.mjs   # optional; needs .cache install
```

`bench.mjs` output:

```text
backend                   recall@3    MRR       build ms    query p50 ms
--------------------------------------------------------------------------
keyword (BM25+PRF)        0.6053      0.6316    1.4176      0.1176
  BM25 only               0.5877      0.6754    -           -
hashed n-gram embed       0.6316      0.7018    19.3656     0.1646

peak RSS 49.0 MiB, vector storage 56 KiB
```

`test.mjs` output ends with:

```text
keyword recall@3=0.6053 mrr=0.6316
embedding recall@3=0.6316 mrr=0.7018
...
16 assertions, 0 failed
ALL TESTS PASSED
```

Optional MiniLM output (cached model):

```text
recall@3 0.807  MRR 0.9649  (keyword recall@3 0.6053, MRR 0.6316)
model load 508.2 ms; 28 docs embedded in 170 ms
query p50 3.1 ms, p95 4.5 ms; peak RSS 173.9 MiB
vectors 42 KiB
```

First run additionally downloads ~23 MB and takes ~4.4 s to load, with peak
RSS ~249 MiB.

`bench_results.json` contains the full per-query rankings; `bench.mjs` and
`test.mjs` require no npm dependencies and perform no network I/O. The optional
MiniLM script prints `SKIP MiniLM: ...` and exits 0 if installation or download
fails, leaving the offline deliverable intact.

---

## 10. What was not done

- No dashboard integration, UI, persistence layer, or index migration.
- No mobile changes; no BLE protocol/spec changes; embeddings never leave the
  desktop.
- No cloud provider, API key, telemetry, or runtime download.
- No private conversations or user-generated chat in the corpus.
- No fp32 ablation, multilingual evaluation, fine-tuning, or mobile battery
  measurement.
- No merge to `main`; work lives on `feat/embeddings-research`.
