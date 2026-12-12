#!/usr/bin/env node
/**
 * OPTIONAL neural baseline: Xenova/all-MiniLM-L6-v2 (quantized, ONNX/WASM via
 * Transformers.js). Not required for the core experiment; if the package or
 * model is unavailable this script prints the reason and exits 0.
 *
 * Model files are cached under experiments/embeddings/.cache/ (gitignored).
 * Run once with network access to populate the cache; later runs are offline.
 *
 *   node experiments/embeddings/minilm.mjs
 */

import { readFileSync } from "node:fs";
import { fileURLToPath, pathToFileURL } from "node:url";
import { dirname, join } from "node:path";
import { performance } from "node:perf_hooks";
import { createRequire } from "node:module";
import { loadFixtures, buildKeywordIndex, evaluate, round, K } from "./bench.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const CACHE = join(HERE, ".cache");
const MODULES = join(CACHE, "node_modules");
const MODEL_ID = "Xenova/all-MiniLM-L6-v2";
const MODEL_VERSION = "2.17.2 @xenova/transformers";
const DIM = 384;
function fail(reason) {
  console.log(`SKIP MiniLM: ${reason}`);
  console.log("The offline hashed-n-gram benchmark is unaffected (bench.mjs / test.mjs).");
  process.exit(0);
}

if (!readFileSync(join(MODULES, "@xenova", "transformers", "package.json"), "utf8")) {
  fail("@xenova/transformers is not installed under .cache/node_modules");
}

const requireFromCache = createRequire(join(CACHE, "loader.cjs"));
let Transformers;
try {
  const pkgPath = requireFromCache.resolve("@xenova/transformers");
  Transformers = await import(pathToFileURL(pkgPath).href);
} catch (err) {
  fail(`cannot import @xenova/transformers (${err.message})`);
}
const { pipeline, env } = Transformers;

env.cacheDir = join(CACHE, "models");
env.allowRemoteModels = true; // first run downloads; cached afterwards
env.allowLocalModels = true;

const { reports, queries } = loadFixtures();
const keyword = buildKeywordIndex(reports);
const kwMetrics = evaluate((q, k) => keyword.search(q, k, { prf: true }), queries);

let extractor;
const tLoad0 = performance.now();
try {
  extractor = await pipeline("feature-extraction", MODEL_ID, { quantized: true });
} catch (err) {
  fail(`model load/download failed (${err.message})`);
}
const loadMs = performance.now() - tLoad0;

let peakRss = process.memoryUsage().rss;
const sample = () => {
  const m = process.memoryUsage();
  if (m.rss > peakRss) peakRss = m.rss;
};

const vectors = new Map();
const tBuild0 = performance.now();
for (const r of reports) {
  const out = await extractor(r.text, { pooling: "mean", normalize: true });
  vectors.set(r.id, Float32Array.from(out.data));
  sample();
}
const buildMs = performance.now() - tBuild0;

function embed(text) {
  return extractor(text, { pooling: "mean", normalize: true }).then((o) => Float32Array.from(o.data));
}
function cosine(a, b) {
  let d = 0;
  for (let i = 0; i < a.length; i++) d += a[i] * b[i];
  return d;
}

const perQuery = [];
let recallSum = 0;
let mrrSum = 0;
const latencies = [];
for (const q of queries) {
  const t0 = performance.now();
  const qv = await embed(q.query);
  const t1 = performance.now();
  latencies.push(t1 - t0);
  const ranked = reports
    .map((r) => ({ id: r.id, score: round(cosine(qv, vectors.get(r.id)), 6) }))
    .sort((a, b) => b.score - a.score || a.id.localeCompare(b.id));
  const top = ranked.slice(0, K).map((r) => r.id);
  const hits = q.expected.filter((id) => top.includes(id));
  const recall = hits.length / q.expected.length;
  let rr = 0;
  for (let i = 0; i < top.length; i++) {
    if (q.expected.includes(top[i])) {
      rr = 1 / (i + 1);
      break;
    }
  }
  recallSum += recall;
  mrrSum += rr;
  perQuery.push({ id: q.id, recall, rr, topK: top, hits });
  sample();
}

latencies.sort((a, b) => a - b);
const p50 = latencies[Math.floor(latencies.length / 2)];
const p95 = latencies[Math.min(latencies.length - 1, Math.floor(latencies.length * 0.95))];
const metrics = {
  recallAt3: round(recallSum / queries.length, 4),
  mrr: round(mrrSum / queries.length, 4),
};
const memory = process.memoryUsage();
const vectorBytes = reports.length * DIM * 4;

const result = {
  available: true,
  measuredHere: true,
  model: { id: MODEL_ID, library: MODEL_VERSION, quantized: true, dim: DIM },
  corpus: { reports: reports.length, queries: queries.length, k: K },
  metrics: { keyword: { recallAt3: kwMetrics.recallAtK, mrr: kwMetrics.mrr }, minilm: metrics },
  latencyMs: {
    modelLoadFirstRun: round(loadMs, 2),
    buildEmbeddings: round(buildMs, 2),
    perDocEmbeddingMean: round(buildMs / reports.length, 2),
    query: { p50: round(p50, 2), p95: round(p95, 2) },
  },
  memory: {
    rss: memory.rss,
    heapUsed: memory.heapUsed,
    peakRss,
    vectorBytes,
    vectorBytesHuman: `${round(vectorBytes / 1024, 1)} KiB`,
  },
  perQuery,
};

console.log("");
console.log("MiniLM (Xenova/all-MiniLM-L6-v2, quantized) — measured here");
console.log(`recall@3 ${metrics.recallAt3}  MRR ${metrics.mrr}  (keyword recall@3 ${kwMetrics.recallAtK}, MRR ${kwMetrics.mrr})`);
console.log(`model load ${round(loadMs, 1)} ms; ${reports.length} docs embedded in ${round(buildMs, 1)} ms`);
console.log(`query p50 ${round(p50, 1)} ms, p95 ${round(p95, 1)} ms; peak RSS ${(peakRss / 1048576).toFixed(1)} MiB`);
console.log(`vectors ${result.memory.vectorBytesHuman}`);
for (const q of perQuery) {
  console.log(`  ${q.id} recall=${q.recall.toFixed(3)} rr=${q.rr.toFixed(3)} top=[${q.topK.join(", ")}] expected=[${queries.find((x) => x.id === q.id).expected.join(", ")}]`);
}
