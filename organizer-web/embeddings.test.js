import test from "node:test";
import assert from "node:assert/strict";
import net from "node:net";
import tls from "node:tls";
import dns from "node:dns";
import {
  createHashedEmbeddingProvider,
  createModelEmbeddingProvider,
  createReportSearch,
  createKeywordIndex,
  reportText,
  tokenize,
  cosine,
  HASHED_MODEL,
} from "./embeddings.js";
import { sampleReports } from "./mock-service.js";

/* Any network attempt fails the test suite. */
const networkAttempts = [];
const block = (label) => () => {
  networkAttempts.push(label);
  throw new Error(`network access blocked by test: ${label}`);
};
globalThis.fetch = block("fetch");
net.Socket.prototype.connect = block("net.Socket.connect");
tls.connect = block("tls.connect");
dns.lookup = block("dns.lookup");
dns.promises.lookup = block("dns.promises.lookup");

function norm(vector) {
  let total = 0;
  for (let i = 0; i < vector.length; i++) total += vector[i] * vector[i];
  return Math.sqrt(total);
}

function assertVectorsEqual(actual, expected, message) {
  assert.equal(actual.length, expected.length, message);
  for (let i = 0; i < actual.length; i++) assert.equal(actual[i], expected[i], `${message} at ${i}`);
}

test("hashed provider is deterministic, normalized, and reports model metadata", async () => {
  const provider = createHashedEmbeddingProvider({ reports: sampleReports });
  assert.equal(provider.available, true);
  assert.equal(provider.loadMs, 0);
  assert.equal(provider.model.id, HASHED_MODEL.id);
  assert.equal(provider.model.version, HASHED_MODEL.version);
  assert.equal(provider.model.dim, 384);
  assert.equal(provider.model.quantized, false);

  const [a] = await provider.embed(["Crowd tightly packed near the west approach"]);
  const [b] = await provider.embed(["Crowd tightly packed near the west approach"]);
  assert.equal(a.length, 384);
  assert.ok(a instanceof Float32Array);
  assertVectorsEqual(a, b, "same text must embed identically");
  assert.ok(Math.abs(norm(a) - 1) < 1e-6);

  const [empty] = await provider.embed([""]);
  assert.equal(norm(empty), 0, "tokenless text has no direction");
});

test("hashed provider keeps distinct reports apart", async () => {
  const provider = createHashedEmbeddingProvider({ reports: sampleReports });
  const vectors = await provider.embed(sampleReports.map(reportText));
  assert.equal(vectors.length, sampleReports.length);
  for (const vector of vectors) assert.ok(Math.abs(norm(vector) - 1) < 1e-6);
  assert.ok(cosine(vectors[0], vectors[1]) < 0.99);
});

test("model provider loads lazily, exposes loadMs, and searches in embedding mode", async () => {
  const groups = [
    ["medical", "aid", "first", "emergency", "injury", "hurt"],
    ["crowd", "packed", "dense", "tight"],
    ["water", "drinking", "hydration"],
    ["blocked", "path", "route", "exit"],
    ["queue", "line", "wait", "slow"],
    ["slippery", "spill", "wet"],
    ["light", "lit", "dark"],
    ["lost", "missing", "separated"],
  ];
  let loaderCalls = 0;
  const loader = async () => {
    loaderCalls++;
    return {
      async embed(texts) {
        return texts.map((text) => {
          const lower = String(text).toLowerCase();
          const vector = new Float32Array(groups.length);
          groups.forEach((words, index) => {
            vector[index] = words.reduce((sum, word) => sum + (lower.includes(word) ? 1 : 0), 0);
          });
          if (!vector.some((value) => value !== 0)) vector[groups.length - 1] = 0.01;
          const length = norm(vector);
          for (let i = 0; i < vector.length; i++) vector[i] /= length;
          return vector;
        });
      },
    };
  };

  const provider = createModelEmbeddingProvider({ loader, reports: sampleReports, dim: groups.length });
  assert.equal(provider.available, false);
  assert.equal(provider.loadMs, null);

  const vectors = await provider.embed(["someone needs medical help"]);
  assert.equal(loaderCalls, 1, "loader runs once");
  assert.equal(provider.available, true);
  assert.ok(provider.loadMs >= 0);
  assert.equal(provider.backend, "model");
  assert.equal(provider.model.dim, groups.length);
  assert.equal(vectors[0].length, groups.length);

  await provider.load();
  assert.equal(loaderCalls, 1, "second load is memoized");

  const search = createReportSearch({ provider, reports: sampleReports, k: 3 });
  assert.equal(search.mode, "embedding");
  await search.warm();
  assert.ok(search.buildMs >= 0);
  const results = await search.search("medical emergency", 3);
  assert.equal(results[0].id, "R-102");
  assert.equal(results[0].backend, "embedding");
});

test("failing loader falls back to keyword search and hashed vectors", async () => {
  const provider = createModelEmbeddingProvider({
    loader: async () => {
      throw new Error("model file missing");
    },
    reports: sampleReports,
  });
  assert.equal(provider.available, false);
  assert.equal(await provider.load(), false);
  assert.equal(provider.available, false);
  assert.match(provider.fallbackReason, /model file missing/);
  assert.equal(provider.backend, "hashed");

  const hashed = createHashedEmbeddingProvider({ reports: sampleReports });
  const [fromModel] = await provider.embed(["queue moving slowly"]);
  const [fromHashed] = await hashed.embed(["queue moving slowly"]);
  assertVectorsEqual(fromModel, fromHashed, "model fallback must return hashed vectors");

  const search = createReportSearch({ provider, reports: sampleReports, k: 3 });
  assert.equal(search.mode, "keyword");
  await search.warm();
  assert.equal(search.mode, "keyword");
  const results = await search.search("medical emergency", 3);
  assert.ok(results.length > 0);
  assert.equal(results[0].id, "R-102");
  for (const hit of results) assert.equal(hit.backend, "keyword");
});

test("loader returning no embed() is treated as unavailable", async () => {
  const provider = createModelEmbeddingProvider({ loader: async () => ({}), reports: sampleReports });
  assert.equal(await provider.load(), false);
  assert.match(provider.fallbackReason, /embed\(texts\)/);
});

test("inference failure after load degrades to the hashed fallback", async () => {
  const provider = createModelEmbeddingProvider({
    loader: async () => ({ async embed() { throw new Error("onnx exploded"); } }),
    reports: sampleReports,
  });
  const [vector] = await provider.embed(["crowd packed"]);
  assert.equal(vector.length, HASHED_MODEL.dim);
  assert.equal(provider.available, false);
  assert.equal(provider.backend, "hashed");
  assert.match(provider.fallbackReason, /onnx exploded/);
});

test("hashed provider returns expected ids for representative paraphrase queries", async () => {
  const provider = createHashedEmbeddingProvider({ reports: sampleReports });
  const search = createReportSearch({ provider, reports: sampleReports, k: 3 });
  const cases = [
    ["crowd tightly packed", "R-104"],
    ["drinking water unavailable", "R-103"],
    ["needs medical assistance", "R-102"],
    ["path partially blocked", "R-101"],
    ["food court queue slow", "R-100"],
    ["slippery ground", "R-099"],
    ["path poorly lit", "R-098"],
    ["person separated from group", "R-097"],
    ["missing person", "R-097"],
    ["medical emergency", "R-102"],
    ["long wait at food", "R-100"],
  ];
  for (const [query, expected] of cases) {
    const ids = (await search.search(query, 3)).map((hit) => hit.id);
    assert.ok(ids.includes(expected), `${query} -> [${ids}] should include ${expected}`);
  }
});

test("keyword fallback handles blank and unmatched queries", async () => {
  const search = createReportSearch({ reports: sampleReports });
  assert.deepEqual(await search.search("   "), []);
  const keyword = createKeywordIndex(sampleReports);
  assert.deepEqual(keyword("submarine sonar calibration", 3), []);
  assert.deepEqual(keyword("medical", 2).map((hit) => hit.id), ["R-102"]);
  assert.ok(tokenize("Crowds are PACKED!").includes("crowd"));
});

test("search does not mutate reports or require network", async () => {
  const snapshot = JSON.stringify(sampleReports);
  const search = createReportSearch({ reports: sampleReports });
  await search.search("medical emergency", 5);
  await search.search("crowd packed", 5);
  assert.equal(JSON.stringify(sampleReports), snapshot);
  assert.deepEqual(networkAttempts, []);
});
