# Offline embeddings experiment

Self-contained research prototype for semantic search / grouping of aggregate
safety and crowd reports on the local LinkUp organizer dashboard.

**No dashboard feature is implemented here.** This directory only measures and
documents options; see [`docs/EMBEDDINGS.md`](../../docs/EMBEDDINGS.md).

## Requirements

- Node.js **24** (no npm dependencies for the core benchmark).
- No network access is needed for `bench.mjs` or `test.mjs`.
- Optional MiniLM run needs `@xenova/transformers` in `.cache/node_modules` and
  a one-time model download (see below).

## Run

From the repository root:

```sh
node experiments/embeddings/bench.mjs
node experiments/embeddings/test.mjs
```

`bench.mjs` prints a summary and writes `bench_results.json`. `test.mjs`
asserts the same numbers, vector invariants, the keyword fallback, and that no
network I/O happened.

## Files

| Path | Purpose |
| --- | --- |
| `fixtures/reports.json` | 28 fictional, non-personal aggregate reports (crowd, queue, blocked exit, medical, lost person, weather, accessibility). |
| `fixtures/queries.json` | 19 paraphrased queries with expected report ids; several deliberately avoid the reports' vocabulary. |
| `bench.mjs` | BM25 + pseudo-relevance keyword baseline; hashed char/word n-gram TF-IDF embedding baseline; metrics, latency, memory; emits `bench_results.json`. |
| `test.mjs` | 16 assertions, including offline enforcement. |
| `minilm.mjs` | Optional real neural baseline (`Xenova/all-MiniLM-L6-v2`, quantized ONNX). |
| `.cache/` | Gitignored installed package + model files for the optional run. |

## What is measured

- **Quality**: recall@3 and MRR over labelled queries, per query and averaged.
- **Build latency**: indexing/embedding all 28 reports.
- **Query latency**: p50/p95 over 100 rounds × 19 queries per backend (warm
  JIT; each query is embedded/search afresh).
- **Memory**: `process.memoryUsage()` before and peak (sampled during build and
  query loops), plus the raw vector footprint.
- **Determinism**: rankings and metrics must be byte-identical across runs;
  timings and memory naturally vary.

Latency is microsecond-scale for the lexical baselines and is noisy under
Windows/WSL scheduling, so treat the p50 ordering between keyword and hashed
embeddings as indicative, not a hard result. MiniLM timings (milliseconds) are
stable enough to compare.

## Offline guarantees

- Core code imports only `node:fs`, `node:path`, `node:url`, `node:perf_hooks`.
- `test.mjs` replaces `fetch`, `net.Socket.prototype.connect`, `tls.connect`,
  `dns.lookup`, and `dns.promises.lookup` with throwing stubs before running
  the pipeline, then asserts there were zero attempts.
- Fixtures are synthetic; `test.mjs` also asserts there are no email addresses
  or phone-number-like strings. No private conversations are used.
- `minilm.mjs` is the only component that can touch the network, and only on
  its first run to download the model. After that the cached files under
  `.cache/models/` are used, and the script works offline.

## Optional MiniLM run

The optional neural baseline is not required for the core deliverable.

```sh
cd experiments/embeddings
npm install --prefix .cache --no-save @xenova/transformers@2.17.2
node minilm.mjs
```

Notes:

- Running npm from a WSL UNC working directory can confuse Windows npm's
  install scripts. If that happens, install in a Windows-local temp directory
  and copy `node_modules` into `experiments/embeddings/.cache/`.
- The quantized model is downloaded from Hugging Face into
  `.cache/models/Xenova/all-MiniLM-L6-v2/` (~23 MB). It is gitignored.
- If installation or download fails, `minilm.mjs` prints `SKIP MiniLM: ...`
  and exits 0; the offline benchmark is unaffected.

## Interpretation

The hashed n-gram baseline is a **subword/lexical** embedding, not a semantic
model. It helps with spelling variants and morphology (`wheel chair` →
`wheelchair`, `wasps` → `wasp`) but does not understand synonymy (`throng` →
`crowd`). The measured quality gain over BM25 is small; the MiniLM run shows
what a real sentence embedding buys. See the main document for numbers,
limitations, and the recommendation.
