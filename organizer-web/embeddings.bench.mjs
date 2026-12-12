#!/usr/bin/env node
/**
 * Local measurement for organizer-web embedding providers.
 *
 *   node organizer-web/embeddings.bench.mjs            # hashed fallback
 *   node organizer-web/embeddings.bench.mjs --neural   # cached MiniLM (if present)
 *        [--rounds=50]
 *
 * No network: the neural run uses experiments/embeddings/.cache only and
 * disables remote model downloads. Nothing is written to disk.
 */

import { readFileSync } from "node:fs";
import { fileURLToPath, pathToFileURL } from "node:url";
import { dirname, join } from "node:path";
import { createRequire } from "node:module";
import { performance } from "node:perf_hooks";
import {
  createHashedEmbeddingProvider,
  createModelEmbeddingProvider,
  createReportSearch,
  createKeywordIndex,
  reportText,
} from "./embeddings.js";
import { sampleReports } from "./mock-service.js";

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = join(HERE, "..");
const RESEARCH = join(ROOT, "experiments", "embeddings");
const CACHE = join(RESEARCH, ".cache");
const K = 3;
const args = process.argv.slice(2);
const neural = args.includes("--neural");
const roundsArg = args.find((value) => value.startsWith("--rounds="));
const rounds = roundsArg ? Math.max(1, Number(roundsArg.split("=")[1]) || 50) : 50;

function loadJson(path, fallback) {
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch {
    return fallback;
  }
}

const fixtureReports = loadJson(join(RESEARCH, "fixtures", "reports.json"), null);
const fixtureQueries = loadJson(join(RESEARCH, "fixtures", "queries.json"), null);
const reports = Array.isArray(fixtureReports) && fixtureReports.length >= 8 ? fixtureReports : sampleReports;
const queries = Array.isArray(fixtureQueries) && fixtureQueries.length >= 1
  ? fixtureQueries
  : [
      { id: "q1", query: "medical emergency", expected: ["R-102"] },
      { id: "q2", query: "crowd packed", expected: ["R-104"] },
      { id: "q3", query: "path blocked", expected: ["R-101"] },
      { id: "q4", query: "food queue slow", expected: ["R-100"] },
    ];

const round = (value, places = 4) => Math.round(value * 10 ** places) / 10 ** places;
const percentile = (sorted, p) => sorted[Math.min(sorted.length - 1, Math.floor((p / 100) * sorted.length))];

function memory() {
  const usage = process.memoryUsage();
  return { rss: usage.rss, heapUsed: usage.heapUsed };
}

function evaluate(search, labelled, k = K) {
  return (async () => {
    let recall = 0;
    let mrr = 0;
    for (const entry of labelled) {
      const results = await search(entry.query, k);
      const ids = results.map((hit) => hit.id);
      recall += entry.expected.filter((id) => ids.includes(id)).length / entry.expected.length;
      const rank = ids.findIndex((id) => entry.expected.includes(id));
      mrr += rank >= 0 ? 1 / (rank + 1) : 0;
    }
    return { recallAtK: round(recall / labelled.length), mrr: round(mrr / labelled.length) };
  })();
}

async function measureQueries(search, labelled, totalRounds) {
  const times = [];
  for (let i = 0; i < totalRounds; i++) {
    for (const entry of labelled) {
      const started = performance.now();
      await search(entry.query, K);
      times.push(performance.now() - started);
    }
  }
  times.sort((a, b) => a - b);
  return {
    samples: times.length,
    mean: round(times.reduce((sum, value) => sum + value, 0) / times.length),
    p50: round(percentile(times, 50)),
    p95: round(percentile(times, 95)),
  };
}

async function benchHashed() {
  const baseline = memory();
  let peakRss = baseline.rss;
  const sample = () => {
    const current = memory();
    if (current.rss > peakRss) peakRss = current.rss;
  };

  const fitStart = performance.now();
  const provider = createHashedEmbeddingProvider({ reports });
  const fitMs = performance.now() - fitStart;
  sample();

  const search = createReportSearch({ provider, reports, k: K });
  const buildStart = performance.now();
  await search.warm();
  const buildMs = performance.now() - buildStart;
  sample();

  const keyword = createKeywordIndex(reports);
  const keywordMetrics = await evaluate((query, k) => Promise.resolve(keyword(query, k)), queries);
  const hashedMetrics = await evaluate(search.search.bind(search), queries, K);
  const latency = await measureQueries((query, k) => search.search(query, k), queries, rounds);
  sample();

  return {
    backend: "hashed",
    model: provider.model,
    corpus: { reports: reports.length, queries: queries.length },
    metrics: { keyword: keywordMetrics, embedding: hashedMetrics },
    timings: { fitMs: round(fitMs), indexBuildMs: round(buildMs), query: latency },
    memory: { baselineRss: baseline.rss, peakRss, deltaRss: peakRss - baseline.rss },
    mode: search.mode,
  };
}

async function benchNeural() {
  let Transformers;
  try {
    const requireFromCache = createRequire(join(CACHE, "loader.cjs"));
    const pkgPath = requireFromCache.resolve("@xenova/transformers");
    Transformers = await import(pathToFileURL(pkgPath).href);
  } catch {
    console.log("SKIP neural: experiments/embeddings/.cache/node_modules/@xenova/transformers not installed");
    console.log("Run the optional setup in experiments/embeddings/README.md first. Hashed results are unaffected.");
    return null;
  }

  const { pipeline, env } = Transformers;
  env.cacheDir = join(CACHE, "models");
  env.allowRemoteModels = false; // offline-only measurement
  env.allowLocalModels = true;

  const modelId = "Xenova/all-MiniLM-L6-v2";
  const loader = async () => {
    const extractor = await pipeline("feature-extraction", modelId, { quantized: true });
    return {
      async embed(texts) {
        const output = await extractor(texts, { pooling: "mean", normalize: true });
        const perVector = output.dims[output.dims.length - 1];
        const vectors = [];
        for (let index = 0; index < texts.length; index++) {
          vectors.push(Float32Array.from(output.data.slice(index * perVector, (index + 1) * perVector)));
        }
        return vectors;
      },
    };
  };

  const baseline = memory();
  let peakRss = baseline.rss;
  const sample = () => {
    const current = memory();
    if (current.rss > peakRss) peakRss = current.rss;
  };

  const provider = createModelEmbeddingProvider({ loader, modelId, reports });
  const search = createReportSearch({ provider, reports, k: K });
  const buildStart = performance.now();
  await search.warm();
  const buildMs = performance.now() - buildStart;
  sample();
  if (!provider.available) {
    console.log(`SKIP neural: ${provider.fallbackReason}`);
    return null;
  }

  const keyword = createKeywordIndex(reports);
  const keywordMetrics = await evaluate((query, k) => Promise.resolve(keyword(query, k)), queries);
  const neuralMetrics = await evaluate(search.search.bind(search), queries, K);
  const latency = await measureQueries((query, k) => search.search(query, k), queries, rounds);
  sample();

  return {
    backend: "model",
    model: provider.model,
    corpus: { reports: reports.length, queries: queries.length },
    metrics: { keyword: keywordMetrics, embedding: neuralMetrics },
    timings: { loadMs: round(provider.loadMs, 2), indexBuildMs: round(buildMs, 2), query: latency },
    memory: { baselineRss: baseline.rss, peakRss, deltaRss: peakRss - baseline.rss },
    mode: search.mode,
  };
}

function print(result) {
  const name = result.backend === "model" ? `model (${result.model.id}, quantized)` : "hashed n-gram TF-IDF (384-d)";
  console.log("");
  console.log(`organizer-web embeddings — ${name}`);
  console.log(`corpus: ${result.corpus.reports} reports, ${result.corpus.queries} labelled queries, k=${K}`);
  console.log(`mode: ${result.mode}`);
  console.log(`quality: keyword recall@3=${result.metrics.keyword.recallAtK} MRR=${result.metrics.keyword.mrr}`);
  console.log(`         embedding recall@3=${result.metrics.embedding.recallAtK} MRR=${result.metrics.embedding.mrr}`);
  if (result.timings.fitMs !== undefined) console.log(`fit: ${result.timings.fitMs} ms`);
  if (result.timings.loadMs !== undefined) console.log(`model load: ${result.timings.loadMs} ms`);
  console.log(`index build: ${result.timings.indexBuildMs} ms (${result.corpus.reports} reports)`);
  console.log(`query latency: mean ${result.timings.query.mean} ms, p50 ${result.timings.query.p50} ms, p95 ${result.timings.query.p95} ms (n=${result.timings.query.samples})`);
  console.log(`memory: baseline RSS ${(result.memory.baselineRss / 1048576).toFixed(1)} MiB, peak ${(result.memory.peakRss / 1048576).toFixed(1)} MiB, delta ${(result.memory.deltaRss / 1048576).toFixed(1)} MiB`);
  console.log("");
}

const result = neural ? await benchNeural() : await benchHashed();
if (result) print(result);
