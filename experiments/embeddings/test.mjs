#!/usr/bin/env node
/**
 * Assertions for the offline embeddings experiment.
 *
 *   node experiments/embeddings/bench.mjs   # produces bench_results.json
 *   node experiments/embeddings/test.mjs
 *
 * Pure Node >= 24, no dependencies, no network. Network primitives are
 * patched to throw before the pipeline runs, proving the default path is
 * fully offline.
 */

import assert from "node:assert/strict";
import { readFileSync, existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import net from "node:net";
import tls from "node:tls";
import dns from "node:dns";
import {
  loadFixtures,
  buildKeywordIndex,
  buildEmbedder,
  embeddingSearch,
  createSearch,
  evaluate,
  cosine,
  K,
} from "./bench.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const RESULTS_PATH = join(HERE, "bench_results.json");

let count = 0;
const results = [];
function check(name, fn) {
  count++;
  try {
    fn();
    results.push({ name, ok: true });
    console.log(`PASS ${name}`);
  } catch (err) {
    results.push({ name, ok: false, error: err.message });
    console.log(`FAIL ${name}: ${err.message}`);
    throw err;
  }
}

/* ---- Offline guard: any network attempt fails the test ---------------- */
const networkAttempts = [];
function blockNetwork() {
  const flag = (what) => () => {
    networkAttempts.push(what);
    throw new Error(`network access blocked by test: ${what}`);
  };
  globalThis.fetch = flag("fetch");
  net.Socket.prototype.connect = flag("net.Socket.connect");
  tls.connect = flag("tls.connect");
  dns.lookup = flag("dns.lookup");
  dns.promises.lookup = flag("dns.promises.lookup");
}
blockNetwork();

const { reports, queries } = loadFixtures();
const ids = new Set(reports.map((r) => r.id));

check("fixtures: >= 24 aggregate reports with unique ids", () => {
  assert.ok(reports.length >= 24, `reports=${reports.length}`);
  assert.equal(ids.size, reports.length);
  for (const r of reports) {
    assert.ok(r.id && r.text && r.category, "report needs id/text/category");
    assert.equal(typeof r.text, "string");
  }
});

check("fixtures: >= 10 queries whose expected ids exist", () => {
  assert.ok(queries.length >= 10, `queries=${queries.length}`);
  for (const q of queries) {
    assert.ok(q.query.length > 0 && Array.isArray(q.expected) && q.expected.length > 0, q.id);
    for (const id of q.expected) assert.ok(ids.has(id), `${q.id} -> unknown ${id}`);
  }
});

check("fixtures: no obvious personal data (emails / phone numbers)", () => {
  const blob = JSON.stringify(reports) + JSON.stringify(queries);
  assert.ok(!/[\w.+-]+@[\w-]+\.[\w.]+/.test(blob), "email address found");
  assert.ok(!/\+?\d[\d\s-]{7,}\d/.test(blob), "phone-like number found");
});

/* ---- Keyword baseline -------------------------------------------------- */
const keyword = buildKeywordIndex(reports);

check("keyword baseline returns expected hits on literal queries", () => {
  const literal = [
    ["ambulance", "r04"],
    ["wheelchair ramp", "r08"],
    ["lost child", "r05"],
  ];
  for (const [query, expectedId] of literal) {
    const top = keyword.search(query, K).map((r) => r.id);
    assert.ok(top.includes(expectedId), `${query} -> [${top}] missing ${expectedId}`);
  }
});

check("keyword baseline returns no results for an out-of-domain query", () => {
  assert.deepEqual(keyword.search("submarine sonar calibration", K), []);
});

/* ---- Metrics: keyword vs embedding ------------------------------------ */
const kwPlain = evaluate((q, k) => keyword.search(q, k, { prf: false }), queries);
const kwPrf = evaluate((q, k) => keyword.search(q, k, { prf: true }), queries);
// BM25 + pseudo-relevance feedback is the designated keyword baseline.
const keywordMetrics = kwPrf;
const embedder = buildEmbedder(reports);
const embMetrics = evaluate((q, k) => embeddingSearch(embedder, reports, q, k), queries);

check("embedding improves recall@3 over the keyword baseline", () => {
  console.log(`     keyword recall@3=${keywordMetrics.recallAtK} mrr=${keywordMetrics.mrr}`);
  console.log(`     embedding recall@3=${embMetrics.recallAtK} mrr=${embMetrics.mrr}`);
  assert.ok(
    embMetrics.recallAtK >= keywordMetrics.recallAtK + 0.02,
    `expected >= +0.02 recall, got ${(embMetrics.recallAtK - keywordMetrics.recallAtK).toFixed(4)}`,
  );
  assert.ok(embMetrics.recallAtK >= 0.6, `embedding recall too low: ${embMetrics.recallAtK}`);
});

check("embedding improves MRR over the keyword baseline", () => {
  assert.ok(embMetrics.mrr > keywordMetrics.mrr, `embedding mrr ${embMetrics.mrr} <= keyword ${keywordMetrics.mrr}`);
});

check("bench_results.json exists and matches the deterministic metrics", () => {
  assert.ok(existsSync(RESULTS_PATH), "run bench.mjs first");
  const recorded = JSON.parse(readFileSync(RESULTS_PATH, "utf8"));
  assert.equal(recorded.corpus.reports, reports.length);
  assert.equal(recorded.corpus.queries, queries.length);
  assert.equal(recorded.metrics.keyword.recallAtK, keywordMetrics.recallAtK);
  assert.equal(recorded.metrics.embedding.recallAtK, embMetrics.recallAtK);
  assert.equal(recorded.metrics.embedding.mrr, embMetrics.mrr);
});

/* ---- Vector properties ------------------------------------------------- */
check("vectors are deterministic", () => {
  const a = embedder.embed("Crowd density at the north gate");
  const b = embedder.embed("Crowd density at the north gate");
  assert.equal(a.length, b.length);
  for (let i = 0; i < a.length; i++) assert.equal(a[i], b[i]);
});

check("vectors are L2-normalized unit length (empty text -> zero vector)", () => {
  const samples = [
    "Crowd density at the north gate",
    "how long until I can get inside",
    "wasps stinging visitors",
  ];
  for (const s of samples) {
    const v = embedder.embed(s);
    let norm = 0;
    for (let i = 0; i < v.length; i++) norm += v[i] * v[i];
    assert.ok(Math.abs(Math.sqrt(norm) - 1) < 1e-5, `norm=${Math.sqrt(norm)} for ${JSON.stringify(s)}`);
  }
  // Documented edge case: text with no tokens has no direction and stays zero.
  const empty = embedder.embed("");
  let emptyNorm = 0;
  for (let i = 0; i < empty.length; i++) emptyNorm += empty[i] * empty[i];
  assert.equal(emptyNorm, 0);
});

check("cosine similarity of a text with itself is 1", () => {
  const v = embedder.embed(reports[0].text);
  assert.ok(Math.abs(cosine(v, v) - 1) < 1e-5);
});

check("stored document vectors match recomputation", () => {
  for (const r of reports) {
    const v = embedder.vectors.get(r.id);
    const fresh = embedder.embed(r.text);
    assert.ok(Math.abs(cosine(v, fresh) - 1) < 1e-5, r.id);
  }
});

/* ---- Fallback ---------------------------------------------------------- */
check("fallback path: embedding disabled returns keyword results", () => {
  const s = createSearch({ reports, enableEmbedding: false });
  assert.equal(s.mode, "keyword");
  assert.match(s.fallbackReason, /disabled/);
  for (const q of queries) {
    assert.deepEqual(s.search(q.query, K), keyword.search(q.query, K));
  }
});

check("fallback path: embedding factory failure returns keyword results", () => {
  const s = createSearch({
    reports,
    enableEmbedding: true,
    embedderFactory: () => {
      throw new Error("model file unavailable");
    },
  });
  assert.equal(s.mode, "keyword");
  assert.match(s.fallbackReason, /model file unavailable/);
  assert.deepEqual(s.search("ambulance", K), keyword.search("ambulance", K));
});

check("search facade: embedding mode exposes embed() and stable model id", () => {
  const s = createSearch({ reports });
  assert.equal(s.mode, "embedding");
  assert.equal(s.model.id, "linkup-hashed-ngram-tfidf");
  assert.ok(s.model.version);
  const v = s.embed("wheelchair ramp");
  assert.ok(v instanceof Float32Array);
  assert.equal(s.search("wheelchair ramp", K)[0].id, "r08");
});

/* ---- No network -------------------------------------------------------- */
check("default pipeline performed no network I/O", () => {
  assert.deepEqual(networkAttempts, [], `attempts: ${networkAttempts.join(", ")}`);
});

/* ---- Summary ----------------------------------------------------------- */
const failed = results.filter((r) => !r.ok).length;
console.log("");
console.log(`fields: maxKeywordRecall=${keywordMetrics.recallAtK} maxEmbeddingRecall=${embMetrics.recallAtK}`);
console.log(`${count} assertions, ${failed} failed`);
if (failed > 0) process.exit(1);
console.log("ALL TESTS PASSED");
