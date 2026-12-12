/**
 * Local embedding providers for the organizer dashboard.
 *
 * All providers are local-only: no network, no cloud API, no telemetry.
 * Report text is aggregate organizer content (category, area, summary) and
 * never includes reporter identities or private conversations.
 *
 * Public surface:
 *   createHashedEmbeddingProvider({ reports, dim })  -> deterministic fallback
 *   createModelEmbeddingProvider({ loader, modelId, reports, fallbackProvider })
 *   createReportSearch({ provider, reports, k })     -> { search, warm, mode, ... }
 *
 * Provider contract (both implementations):
 *   { model: { id, version, dim, quantized }, available, loadMs, backend,
 *     fallbackReason, load(), embed(texts) -> Promise<Float32Array[]> }
 * Vectors are L2-normalized; cosine similarity is a dot product.
 */

export const HASHED_MODEL = Object.freeze({
  id: "linkup-hashed-ngram-tfidf",
  version: "1.0.0",
  dim: 384,
  quantized: false,
});

export const DEFAULT_MODEL = Object.freeze({
  id: "Xenova/all-MiniLM-L6-v2",
  version: "transformers.js@2.17.2",
  dim: 384,
  quantized: true,
});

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
  "one", "two", "three", "due",
]);

const FEATURE_WEIGHTS = Object.freeze({ word: 1, bigram: 0.6, char: 0.45, compact: 0.5 });
const now = () => globalThis.performance?.now?.() ?? Date.now();

export function reportText(report) {
  return [report.category, report.area, report.summary, report.text]
    .filter((part) => typeof part === "string" && part.length > 0)
    .join(" ")
    .trim();
}

function stem(word) {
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

function surfaceWords(text) {
  return String(text)
    .toLowerCase()
    .normalize("NFKD")
    .replace(/[^a-z0-9]+/g, " ")
    .trim()
    .split(" ")
    .filter((t) => t.length > 0 && !STOPWORDS.has(t));
}

function fnv1a(str) {
  let h = 0x811c9dc5;
  for (let i = 0; i < str.length; i++) {
    h ^= str.charCodeAt(i);
    h = Math.imul(h, 0x01000193);
  }
  return h >>> 0;
}

function extractFeatures(text) {
  const toks = tokenize(text);
  const surface = surfaceWords(text);
  const counts = new Map();
  const add = (key, weight) => counts.set(key, (counts.get(key) || 0) + weight);
  for (let i = 0; i < toks.length; i++) {
    add("w:" + toks[i], FEATURE_WEIGHTS.word);
    if (i + 1 < toks.length) add("b:" + toks[i] + "_" + toks[i + 1], FEATURE_WEIGHTS.bigram);
  }
  for (const token of surface) {
    const padded = "<" + token + ">";
    for (let n = 3; n <= 5; n++) {
      for (let j = 0; j + n <= padded.length; j++) add("c:" + padded.slice(j, j + n), FEATURE_WEIGHTS.char);
    }
  }
  const compact = surface.join("");
  for (let i = 0; i + 4 <= compact.length; i++) add("p:" + compact.slice(i, i + 4), FEATURE_WEIGHTS.compact);
  return counts;
}

function normalize(vec) {
  let norm = 0;
  for (let i = 0; i < vec.length; i++) norm += vec[i] * vec[i];
  norm = Math.sqrt(norm);
  if (norm > 0) for (let i = 0; i < vec.length; i++) vec[i] /= norm;
  return vec;
}

export function cosine(a, b) {
  let dot = 0;
  for (let i = 0; i < a.length; i++) dot += a[i] * b[i];
  return dot;
}

/**
 * Deterministic, dependency-free fallback. It is a subword/lexical model, not
 * a semantic one: it handles spelling and morphology, not synonymy.
 */
export function createHashedEmbeddingProvider({ reports = [], dim = HASHED_MODEL.dim } = {}) {
  const documentTexts = reports.map((report) => (typeof report === "string" ? report : reportText(report)));
  const df = new Map();
  for (const text of documentTexts) {
    for (const key of extractFeatures(text).keys()) df.set(key, (df.get(key) || 0) + 1);
  }
  const N = documentTexts.length;
  const idf = new Map();
  let maxIdf = 1;
  for (const [key, count] of df) {
    const value = Math.log((N + 1) / (count + 1)) + 1;
    idf.set(key, value);
    if (value > maxIdf) maxIdf = value;
  }

  function embedOne(text) {
    const vec = new Float32Array(dim);
    for (const [key, tf] of extractFeatures(text)) {
      const weight = (1 + Math.log(tf)) * (idf.get(key) ?? maxIdf);
      const index = fnv1a(key) % dim;
      const sign = (fnv1a("sign:" + key) & 1) === 0 ? 1 : -1;
      vec[index] += sign * weight;
    }
    return normalize(vec);
  }

  const provider = {
    model: { ...HASHED_MODEL, dim },
    available: true,
    loadMs: 0,
    backend: "hashed",
    fallbackReason: null,
    async load() {
      return true;
    },
    async embed(texts) {
      if (!Array.isArray(texts)) throw new TypeError("embed(texts) expects an array of strings");
      return texts.map((text) => embedOne(text));
    },
  };
  return provider;
}

/**
 * Wraps a lazily-created neural embedder (for example a Transformers.js
 * pipeline). If the loader or inference fails, `embed()` returns hashed
 * fallback vectors and `available` stays false (or flips to false).
 */
export function createModelEmbeddingProvider({
  loader,
  modelId,
  reports = [],
  dim,
  quantized = true,
  fallbackProvider,
  model,
} = {}) {
  if (typeof loader !== "function") throw new Error("createModelEmbeddingProvider requires a loader() function");
  const fallback = fallbackProvider ?? createHashedEmbeddingProvider({ reports, dim: dim ?? HASHED_MODEL.dim });
  const modelInfo = {
    id: modelId ?? DEFAULT_MODEL.id,
    version: model?.version ?? DEFAULT_MODEL.version,
    dim: dim ?? model?.dim ?? DEFAULT_MODEL.dim,
    quantized: model?.quantized ?? quantized,
  };

  let impl = null;
  let loadPromise = null;
  let available = false;
  let loadMs = null;
  let backend = "model";
  let fallbackReason = null;

  async function load() {
    if (loadPromise) return loadPromise;
    loadPromise = (async () => {
      const started = now();
      try {
        const loaded = await loader();
        if (!loaded || typeof loaded.embed !== "function") {
          throw new Error("loader() must return an object with embed(texts)");
        }
        impl = loaded;
        available = true;
        backend = "model";
        loadMs = now() - started;
        return true;
      } catch (error) {
        impl = null;
        available = false;
        backend = fallback.backend;
        fallbackReason = `model unavailable: ${error?.message ?? String(error)}`;
        loadMs = now() - started;
        return false;
      }
    })();
    return loadPromise;
  }

  return {
    model: modelInfo,
    get available() {
      return available;
    },
    get loadMs() {
      return loadMs;
    },
    get backend() {
      return backend;
    },
    get fallbackReason() {
      return fallbackReason;
    },
    get activeModel() {
      return backend === "model" ? modelInfo : fallback.model;
    },
    load,
    async embed(texts) {
      if (!Array.isArray(texts)) throw new TypeError("embed(texts) expects an array of strings");
      if (!available) await load();
      if (!available || !impl) return fallback.embed(texts);
      try {
        const vectors = await impl.embed(texts);
        if (!Array.isArray(vectors) || vectors.length !== texts.length) {
          throw new Error("embedder returned an unexpected number of vectors");
        }
        return vectors;
      } catch (error) {
        available = false;
        backend = fallback.backend;
        fallbackReason = `inference failed: ${error?.message ?? String(error)}`;
        return fallback.embed(texts);
      }
    },
  };
}

/* ------------------------------------------------------------------ */
/* Keyword fallback (BM25, no dependencies)                            */
/* ------------------------------------------------------------------ */

export function createKeywordIndex(reports) {
  const docs = reports.map((report) => ({ id: report.id, tokens: tokenize(reportText(report)) }));
  const df = new Map();
  let totalLength = 0;
  for (const doc of docs) {
    totalLength += doc.tokens.length;
    for (const token of new Set(doc.tokens)) df.set(token, (df.get(token) || 0) + 1);
  }
  const N = docs.length;
  const avgdl = N ? totalLength / N : 0;
  const k1 = 1.2;
  const b = 0.75;
  const idf = new Map();
  for (const [token, count] of df) idf.set(token, Math.log(1 + (N - count + 0.5) / (count + 0.5)));

  return function search(query, k = 5) {
    const terms = tokenize(query);
    if (!terms.length || !N) return [];
    return docs
      .map((doc) => {
        const frequencies = new Map();
        for (const token of doc.tokens) frequencies.set(token, (frequencies.get(token) || 0) + 1);
        let score = 0;
        for (const term of terms) {
          const tf = frequencies.get(term);
          if (!tf) continue;
          score += (idf.get(term) || 0) * (tf * (k1 + 1)) / (tf + k1 * (1 - b + (b * doc.tokens.length) / (avgdl || 1)));
        }
        return { id: doc.id, score };
      })
      .filter((entry) => entry.score > 0)
      .sort((a, b2) => b2.score - a.score || a.id.localeCompare(b2.id))
      .slice(0, k)
      .map((entry) => ({ ...entry, backend: "keyword" }));
  };
}

/* ------------------------------------------------------------------ */
/* Report search facade                                                */
/* ------------------------------------------------------------------ */

/**
 * @param {object} options
 * @param {object} [options.provider] embedding provider (defaults to hashed)
 * @param {Array} options.reports aggregate report records
 * @param {number} [options.k=5] default result count
 */
export function createReportSearch({ provider, reports = [], k = 5 } = {}) {
  const activeProvider = provider ?? createHashedEmbeddingProvider({ reports });
  const keywordSearch = createKeywordIndex(reports);
  const texts = reports.map(reportText);
  let vectors = null;
  let indexPromise = null;
  let buildMs = null;
  let lastError = null;

  async function buildIndex() {
    if (vectors) return true;
    if (!indexPromise) {
      indexPromise = (async () => {
        const started = now();
        await activeProvider.load();
        if (!activeProvider.available) return false;
        const embedded = await activeProvider.embed(texts);
        if (!Array.isArray(embedded) || embedded.length !== reports.length) {
          throw new Error("provider returned an unexpected number of vectors");
        }
        vectors = new Map(reports.map((report, index) => [report.id, embedded[index]]));
        buildMs = now() - started;
        return true;
      })().catch((error) => {
        lastError = error?.message ?? String(error);
        vectors = null;
        return false;
      });
    }
    return indexPromise;
  }

  return {
    get mode() {
      return activeProvider.available ? "embedding" : "keyword";
    },
    get model() {
      return activeProvider.available ? (activeProvider.activeModel ?? activeProvider.model) : null;
    },
    get provider() {
      return activeProvider;
    },
    get buildMs() {
      return buildMs;
    },
    get fallbackReason() {
      return activeProvider.fallbackReason ?? lastError;
    },
    async warm() {
      await buildIndex();
      return this.mode;
    },
    async search(query, limit = k) {
      if (typeof query !== "string" || !query.trim()) return [];
      const ok = await buildIndex();
      if (ok && activeProvider.available && vectors) {
        try {
          const [queryVector] = await activeProvider.embed([query]);
          const expectedDim = reports.length ? vectors.get(reports[0].id).length : 0;
          if (queryVector && queryVector.length === expectedDim) {
            return reports
              .map((report) => ({ id: report.id, score: cosine(queryVector, vectors.get(report.id)) }))
              .sort((a, b) => b.score - a.score || a.id.localeCompare(b.id))
              .slice(0, limit)
              .map((entry) => ({ ...entry, backend: "embedding" }));
          }
          lastError = "provider returned a vector with an unexpected dimension";
        } catch (error) {
          lastError = error?.message ?? String(error);
        }
      }
      return keywordSearch(query, limit);
    },
  };
}
