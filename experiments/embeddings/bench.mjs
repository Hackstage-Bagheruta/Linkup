#!/usr/bin/env node
/**
 * Offline benchmark: keyword (BM25 + pseudo-relevance feedback) vs a local
 * hashed n-gram TF-IDF embedding baseline for the LinkUp organizer dashboard.
 *
 * Pure Node >= 24. No npm dependencies, no network, no private data.
 *
 *   node experiments/embeddings/bench.mjs
 *
 * Writes experiments/embeddings/bench_results.json (rankings are deterministic;
 * timing/memory numbers naturally vary between runs).
 */

import { readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath, pathToFileURL } from "node:url";
import { dirname, join } from "node:path";
import { performance } from "node:perf_hooks";

export const K = 3;
export const EMBEDDING_MODEL = Object.freeze({
  id: "linkup-hashed-ngram-tfidf",
  version: "1.0.0",
  dim: 512,
  features: "word unigram + word bigram + char 3-5 gram + compact 4-gram, signed feature hashing, sublinear tf, corpus idf, L2 normalized",
});

const HERE = dirname(fileURLToPath(import.meta.url));
const REPORTS_PATH = join(HERE, "fixtures", "reports.json");
const QUERIES_PATH = join(HERE, "fixtures", "queries.json");
const RESULTS_PATH = join(HERE, "bench_results.json");

/* ------------------------------------------------------------------ */
/* Text processing                                                     */
/* ------------------------------------------------------------------ */

const STOPWORDS = new Set([
  "a", "an", "the", "and", "or", "but", "if", "then", "than", "so", "such",
  "of", "to", "is", "are", "was", "were", "be", "been", "being", "am",
  "in", "on", "at", "by", "for", "with", "from", "into", "onto", "over",
  "under", "above", "below", "near", "as", "it", "its", "this", "that",
  "these", "those", "there", "here", "i", "we", "you", "they", "he", "she",
  "them", "their", "our", "my", "me", "us", "his", "her", "who", "what",
  "which", "when", "where", "why", "how", "do", "does", "did", "doing",
  "have", "has", "had", "having", "will", "would", "shall", "should",
  "may", "might", "must", "can", "could", "very", "too", "also", "just",
  "about", "after", "before", "during", "while", "some", "any", "all",
  "more", "most", "other", "up", "down", "out", "off", "again", "still",
  "only", "own", "same", "both", "each", "few", "many", "much", "several",
  "one", "two", "three", "due", "being",
]);

/** Light, deterministic suffix stripping. Kept deliberately simple and reported as such. */
export function stem(word) {
  let w = word;
  if (w.length > 4 && w.endsWith("ies")) return w.slice(0, -3) + "y";
  if (w.length > 6 && w.endsWith("ing")) {
    w = w.slice(0, -3);
    if (/([b-df-hj-np-tv-z])\1$/.test(w)) w = w.slice(0, -1);
    return w;
  }
  if (w.length > 5 && w.endsWith("ed")) return w.slice(0, -2);
  if (w.length > 4 && w.endsWith("es")) return w.slice(0, -2);
  if (w.length > 3 && w.endsWith("s") && !w.endsWith("ss")) return w.slice(0, -1);
  return w;
}

export function tokenize(text) {
  return String(text)
    .toLowerCase()
    .normalize("NFKD")
    .replace(/[^a-z0-9]+/g, " ")
    .trim()
    .split(" ")
    .filter((t) => t.length > 0 && !STOPWORDS.has(t))
    .map(stem);
}

/* ------------------------------------------------------------------ */
/* Hashing helpers                                                     */
/* ------------------------------------------------------------------ */

function fnv1a(str) {
  let h = 0x811c9dc5;
  for (let i = 0; i < str.length; i++) {
    h ^= str.charCodeAt(i);
    h = Math.imul(h, 0x01000193);
  }
  return h >>> 0;
}

function featureIndex(key, dim) {
  return fnv1a(key) % dim;
}

function featureSign(key) {
  return (fnv1a("sign:" + key) & 1) === 0 ? 1 : -1;
}

/* ------------------------------------------------------------------ */
/* Keyword baseline: BM25, optionally with pseudo-relevance feedback   */
/* ------------------------------------------------------------------ */

export function buildKeywordIndex(reports, { k1 = 1.2, b = 0.75 } = {}) {
  const docs = reports.map((r) => ({ id: r.id, tokens: tokenize(r.text) }));
  const df = new Map();
  let totalLen = 0;
  for (const d of docs) {
    totalLen += d.tokens.length;
    const seen = new Set();
    for (const t of d.tokens) {
      if (seen.has(t)) continue;
      seen.add(t);
      df.set(t, (df.get(t) || 0) + 1);
    }
  }
  const avgdl = totalLen / docs.length;
  const N = docs.length;
  const idf = new Map();
  for (const [t, n] of df) idf.set(t, Math.log(1 + (N - n + 0.5) / (n + 0.5)));

  function scoreTokens(queryTokens) {
    return docs.map((d) => {
      const tf = new Map();
      for (const t of d.tokens) tf.set(t, (tf.get(t) || 0) + 1);
      let score = 0;
      for (const q of queryTokens) {
        const f = tf.get(q);
        if (!f) continue;
        const w = idf.get(q) || 0;
        score += w * (f * (k1 + 1)) / (f + k1 * (1 - b + (b * d.tokens.length) / avgdl));
      }
      return { id: d.id, score };
    });
  }

  function rank(scores) {
    return scores
      .filter((s) => s.score > 0)
      .sort((a, b2) => b2.score - a.score || a.id.localeCompare(b2.id));
  }

  function search(query, k = K, { prf = false } = {}) {
    const qTokens = tokenize(query);
    if (qTokens.length === 0) return [];
    let scored = scoreTokens(qTokens);
    let ranked = rank(scored);
    if (prf && ranked.length > 0) {
      // Pseudo-relevance feedback: mine up to 4 frequent new terms from the
      // initial top 3 reports and re-score with half weight.
      const topDocs = new Set(ranked.slice(0, 3).map((r) => r.id));
      const counts = new Map();
      for (const d of docs) {
        if (!topDocs.has(d.id)) continue;
        for (const t of d.tokens) {
          if (qTokens.includes(t)) continue;
          counts.set(t, (counts.get(t) || 0) + 1);
        }
      }
      const expansion = [...counts.entries()]
        .sort((a, b2) => b2[1] - a[1] || a[0].localeCompare(b2[0]))
        .slice(0, 4)
        .map(([t]) => t);
      if (expansion.length > 0) {
        const weighted = [...qTokens, ...expansion.map((t) => ({ t, w: 0.5 }))];
        const expanded = docs.map((d) => {
          const tf = new Map();
          for (const t of d.tokens) tf.set(t, (tf.get(t) || 0) + 1);
          let score = 0;
          for (const item of weighted) {
            const t = typeof item === "string" ? item : item.t;
            const qw = typeof item === "string" ? 1 : item.w;
            const f = tf.get(t);
            if (!f) continue;
            const w = idf.get(t) || 0;
            score += qw * w * (f * (k1 + 1)) / (f + k1 * (1 - b + (b * d.tokens.length) / avgdl));
          }
          return { id: d.id, score };
        });
        ranked = rank(expanded);
      }
    }
    return ranked.slice(0, k).map((r) => ({ id: r.id, score: round(r.score, 6), backend: "keyword" }));
  }

  return { search, docs, df, idf, avgdl, k1, b };
}

/* ------------------------------------------------------------------ */
/* Embedding baseline: hashed char/word n-gram TF-IDF, cosine          */
/* ------------------------------------------------------------------ */

export const FEATURE_WEIGHTS = Object.freeze({ word: 1, bigram: 0.6, char: 0.45, compact: 0.5 });

function extractFeatures(text) {
  const toks = tokenize(text);
  // Unstemmed surface words keep suffix information for the char n-grams.
  const surface = String(text)
    .toLowerCase()
    .normalize("NFKD")
    .replace(/[^a-z0-9]+/g, " ")
    .trim()
    .split(" ")
    .filter((t) => t.length > 0 && !STOPWORDS.has(t));
  const counts = new Map();
  const add = (key, weight) => counts.set(key, (counts.get(key) || 0) + weight);
  for (let i = 0; i < toks.length; i++) {
    add("w:" + toks[i], FEATURE_WEIGHTS.word);
    if (i + 1 < toks.length) add("b:" + toks[i] + "_" + toks[i + 1], FEATURE_WEIGHTS.bigram);
  }
  for (const tok of surface) {
    const padded = "<" + tok + ">";
    for (let n = 3; n <= 5; n++) {
      for (let j = 0; j + n <= padded.length; j++) {
        add("c:" + padded.slice(j, j + n), FEATURE_WEIGHTS.char);
      }
    }
  }
  // Compact whole-text 4-grams let "wheel chair" meet "wheelchair" and give
  // short texts a phrase-level signal.
  const compact = surface.join("");
  for (let i = 0; i + 4 <= compact.length; i++) {
    add("p:" + compact.slice(i, i + 4), FEATURE_WEIGHTS.compact);
  }
  return counts;
}

export function buildEmbedder(reports, { dim = EMBEDDING_MODEL.dim } = {}) {
  const docs = reports.map((r) => ({ id: r.id, counts: extractFeatures(r.text) }));
  const df = new Map();
  for (const d of docs) {
    for (const key of d.counts.keys()) df.set(key, (df.get(key) || 0) + 1);
  }
  const N = docs.length;
  const idf = new Map();
  let maxIdf = 0;
  for (const [key, n] of df) {
    const v = Math.log((N + 1) / (n + 1)) + 1;
    idf.set(key, v);
    if (v > maxIdf) maxIdf = v;
  }

  function embed(text) {
    const counts = extractFeatures(text);
    const vec = new Float32Array(dim);
    for (const [key, tf] of counts) {
      const idfv = idf.has(key) ? idf.get(key) : maxIdf;
      const weight = (1 + Math.log(tf)) * idfv;
      vec[featureIndex(key, dim)] += featureSign(key) * weight;
    }
    let norm = 0;
    for (let i = 0; i < dim; i++) norm += vec[i] * vec[i];
    norm = Math.sqrt(norm);
    if (norm > 0) for (let i = 0; i < dim; i++) vec[i] /= norm;
    return vec;
  }

  const vectors = new Map();
  for (const d of docs) vectors.set(d.id, embed(reports.find((r) => r.id === d.id).text));

  return { model: { ...EMBEDDING_MODEL, dim }, embed, vectors, idf, df, dim };
}

export function cosine(a, b) {
  let dot = 0;
  for (let i = 0; i < a.length; i++) dot += a[i] * b[i];
  return dot;
}

export function embeddingSearch(embedder, reports, query, k = K) {
  const qv = embedder.embed(query);
  return reports
    .map((r) => ({ id: r.id, score: round(cosine(qv, embedder.vectors.get(r.id)), 6) }))
    .sort((a, b) => b.score - a.score || a.id.localeCompare(b.id))
    .slice(0, k)
    .map((r) => ({ ...r, backend: "embedding" }));
}

/* ------------------------------------------------------------------ */
/* Search facade with keyword fallback                                 */
/* ------------------------------------------------------------------ */

/**
 * Minimal proposed API surface:
 *   const s = createSearch({ reports });
 *   s.embed(text) -> Float32Array (unit length)
 *   s.search(query, k) -> [{ id, score, backend }]
 *   s.model -> { id, version, dim }
 *   s.mode -> "embedding" | "keyword"
 *   s.fallbackReason -> null | string
 */
export function createSearch({ reports, enableEmbedding = true, embedderFactory }) {
  const keyword = buildKeywordIndex(reports);
  let embedder = null;
  let fallbackReason = null;
  if (enableEmbedding) {
    try {
      embedder = embedderFactory ? embedderFactory(reports) : buildEmbedder(reports);
    } catch (err) {
      embedder = null;
      fallbackReason = `embedding unavailable: ${err && err.message ? err.message : String(err)}`;
    }
  } else {
    fallbackReason = "embedding disabled";
  }
  const vectorCache = new Map();
  return {
    mode: embedder ? "embedding" : "keyword",
    fallbackReason,
    model: embedder ? embedder.model : null,
    keywordIndex: keyword,
    embed(text) {
      if (!embedder) throw new Error(fallbackReason || "embedding unavailable");
      if (vectorCache.has(text)) return vectorCache.get(text);
      const v = embedder.embed(text);
      vectorCache.set(text, v);
      return v;
    },
    search(query, k = K) {
      if (!embedder) return keyword.search(query, k);
      // If embedding the query fails at runtime, fall back rather than throw.
      try {
        const qv = embedder.embed(query);
        return reports
          .map((r) => ({ id: r.id, score: round(cosine(qv, embedder.vectors.get(r.id)), 6) }))
          .sort((a, b) => b.score - a.score || a.id.localeCompare(b.id))
          .slice(0, k)
          .map((r) => ({ ...r, backend: "embedding" }));
      } catch (err) {
        fallbackReason = `query embedding failed: ${err && err.message ? err.message : String(err)}`;
        return keyword.search(query, k);
      }
    },
  };
}

/* ------------------------------------------------------------------ */
/* Evaluation                                                          */
/* ------------------------------------------------------------------ */

export function evaluate(searchFn, queries, k = K) {
  const perQuery = [];
  let recallSum = 0;
  let mrrSum = 0;
  for (const q of queries) {
    const results = searchFn(q.query, k);
    const ids = results.map((r) => r.id);
    const hits = q.expected.filter((id) => ids.includes(id));
    const recall = q.expected.length ? hits.length / q.expected.length : 0;
    let rr = 0;
    for (let i = 0; i < ids.length; i++) {
      if (q.expected.includes(ids[i])) {
        rr = 1 / (i + 1);
        break;
      }
    }
    recallSum += recall;
    mrrSum += rr;
    perQuery.push({ id: q.id, recallAtK: recall, reciprocalRank: rr, topK: ids, hits });
  }
  return {
    k,
    recallAtK: round(recallSum / queries.length, 4),
    mrr: round(mrrSum / queries.length, 4),
    perQuery,
  };
}

export function round(x, p) {
  const f = 10 ** p;
  return Math.round(x * f) / f;
}

function percentile(sorted, p) {
  if (sorted.length === 0) return 0;
  const idx = Math.min(sorted.length - 1, Math.floor((p / 100) * sorted.length));
  return sorted[idx];
}

function memSnapshot() {
  const m = process.memoryUsage();
  return { rss: m.rss, heapUsed: m.heapUsed, external: m.external, arrayBuffers: m.arrayBuffers };
}

function measureQueries(searchFn, queries, rounds = 50) {
  const times = [];
  for (let round = 0; round < rounds; round++) {
    for (const q of queries) {
      const t0 = performance.now();
      searchFn(q.query, K);
      times.push(performance.now() - t0);
    }
  }
  times.sort((a, b) => a - b);
  return {
    samples: times.length,
    mean: round(times.reduce((a, b) => a + b, 0) / times.length, 4),
    p50: round(percentile(times, 50), 4),
    p95: round(percentile(times, 95), 4),
    min: round(times[0], 4),
    max: round(times[times.length - 1], 4),
  };
}

/* ------------------------------------------------------------------ */
/* Main                                                                */
/* ------------------------------------------------------------------ */

export function loadFixtures() {
  const reports = JSON.parse(readFileSync(REPORTS_PATH, "utf8"));
  const queries = JSON.parse(readFileSync(QUERIES_PATH, "utf8"));
  if (reports.length < 24) throw new Error(`expected >= 24 reports, got ${reports.length}`);
  if (queries.length < 10) throw new Error(`expected >= 10 queries, got ${queries.length}`);
  return { reports, queries };
}

export function runBench({ rounds = 100 } = {}) {
  const { reports, queries } = loadFixtures();
  const memBefore = memSnapshot();
  let peakRss = memBefore.rss;
  let peakHeap = memBefore.heapUsed;
  const sample = () => {
    const m = memSnapshot();
    if (m.rss > peakRss) peakRss = m.rss;
    if (m.heapUsed > peakHeap) peakHeap = m.heapUsed;
  };

  // Keyword baseline
  const tKeywordBuild0 = performance.now();
  const keyword = buildKeywordIndex(reports);
  const keywordBuildMs = performance.now() - tKeywordBuild0;
  sample();

  const kwPlain = evaluate((q, k) => keyword.search(q, k, { prf: false }), queries);
  const kwPrf = evaluate((q, k) => keyword.search(q, k, { prf: true }), queries);

  const keywordLatency = measureQueries((q, k) => keyword.search(q, k, { prf: true }), queries, rounds);
  sample();

  // Embedding baseline
  const tEmbedBuild0 = performance.now();
  const embedder = buildEmbedder(reports);
  const embedBuildMs = performance.now() - tEmbedBuild0;
  sample();
  for (let i = 0; i < reports.length; i++) sample();

  const emb = evaluate((q, k) => embeddingSearch(embedder, reports, q, k), queries);
  const embeddingLatency = measureQueries((q, k) => embeddingSearch(embedder, reports, q, k), queries, rounds);
  sample();

  const perQuery = queries.map((q, i) => ({
    id: q.id,
    query: q.query,
    expected: q.expected,
    keywordTopK: kwPrf.perQuery[i].topK,
    keywordRecall: kwPrf.perQuery[i].recallAtK,
    embeddingTopK: emb.perQuery[i].topK,
    embeddingRecall: emb.perQuery[i].recallAtK,
  }));

  const betterKeyword = kwPrf;
  const vectorBytes = reports.length * EMBEDDING_MODEL.dim * 4;

  const results = {
    schema: 1,
    corpus: { reports: reports.length, queries: queries.length, k: K },
    config: {
      embeddingModel: EMBEDDING_MODEL,
      keywordModel: { name: "bm25+prf", k1: keyword.k1, b: keyword.b, stemming: "light-suffix", stopwords: true, prf: { docs: 3, expansionTerms: 4, weight: 0.5 } },
    },
    metrics: {
      keyword: { selected: "bm25+prf", ...betterKeyword },
      keywordPlainBm25: kwPlain,
      embedding: emb,
      delta: {
        recallAtK: round(emb.recallAtK - betterKeyword.recallAtK, 4),
        mrr: round(emb.mrr - betterKeyword.mrr, 4),
      },
    },
    latencyMs: {
      keyword: { build: round(keywordBuildMs, 4), query: keywordLatency },
      embedding: { build: round(embedBuildMs, 4), query: embeddingLatency },
    },
    memory: {
      before: memBefore,
      peak: { rss: peakRss, heapUsed: peakHeap },
      deltaHeapUsed: peakHeap - memBefore.heapUsed,
      vectorBytes,
      vectorBytesHuman: `${round(vectorBytes / 1024, 1)} KiB`,
    },
    perQuery,
  };
  return { results, keyword, embedder };
}

function printSummary(results) {
  const { metrics, latencyMs, memory, corpus } = results;
  const pad = (s, n) => String(s).padEnd(n);
  console.log("");
  console.log("LinkUp offline embeddings benchmark");
  console.log(`corpus: ${corpus.reports} aggregate reports, ${corpus.queries} paraphrased queries, k=${corpus.k}`);
  console.log("");
  console.log(pad("backend", 26) + pad("recall@3", 12) + pad("MRR", 10) + pad("build ms", 12) + "query p50 ms");
  console.log("-".repeat(74));
  console.log(pad("keyword (BM25+PRF)", 26) + pad(metrics.keyword.recallAtK, 12) + pad(metrics.keyword.mrr, 10) + pad(latencyMs.keyword.build, 12) + latencyMs.keyword.query.p50);
  console.log(pad("  BM25 only", 26) + pad(metrics.keywordPlainBm25.recallAtK, 12) + pad(metrics.keywordPlainBm25.mrr, 10) + pad("-", 12) + "-");
  console.log(pad("hashed n-gram embed", 26) + pad(metrics.embedding.recallAtK, 12) + pad(metrics.embedding.mrr, 10) + pad(latencyMs.embedding.build, 12) + latencyMs.embedding.query.p50);
  console.log("");
  console.log(`peak RSS ${(memory.peak.rss / 1048576).toFixed(1)} MiB, vector storage ${memory.vectorBytesHuman}`);
  console.log(`wrote ${RESULTS_PATH}`);
  console.log("");
}

function isMain() {
  return process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href;
}

if (isMain()) {
  const { results } = runBench();
  writeFileSync(RESULTS_PATH, JSON.stringify(results, null, 2) + "\n");
  printSummary(results);
}
