/**
 * HyperLogLog (64-bit) passive crowd estimator for BLE device addresses
 * and per-stage crowd aggregation.
 *
 * Pure, deterministic, zero-dependency module.
 * Uses non-cryptographic FNV-1a 64-bit + SplitMix64 finalizer for uniform
 * bit distribution across sequential/structured BLE MAC addresses.
 */

const MASK64 = 0xffffffffffffffffn;
const FNV1A_64_OFFSET = 0xcbf29ce484222325n;
const FNV1A_64_PRIME = 0x100000001b3n;

export const DEFAULT_HLL_PRECISION = 11; // m = 2048 registers = 2048 bytes (2 KB), SE ~ 2.30%

export const DEFAULT_CROWD_THRESHOLDS = Object.freeze({
  moderate: 50,
  high: 250,
  packed: 1000,
});

/**
 * Normalize a BLE device address (e.g. "aa:bb:cc:dd:ee:ff", "AA-BB-CC-DD-EE-FF")
 * or arbitrary device identifier string into canonical UTF-8 bytes.
 *
 * If the input is a Uint8Array, it is returned as-is.
 *
 * @param {string | Uint8Array} deviceAddr
 * @returns {Uint8Array}
 */
export function normalizeBleAddress(deviceAddr) {
  if (deviceAddr instanceof Uint8Array) {
    if (deviceAddr.length === 0) {
      throw new RangeError('deviceAddr byte array must not be empty');
    }
    return deviceAddr;
  }
  if (typeof deviceAddr !== 'string') {
    throw new TypeError('deviceAddr must be a string or Uint8Array');
  }
  const trimmed = deviceAddr.trim();
  if (trimmed.length === 0) {
    throw new RangeError('deviceAddr string must not be empty');
  }

  // Canonicalize MAC-like strings by removing ':' and '-' and uppercasing
  const canonical = trimmed.replace(/[:-]/g, '').toUpperCase();
  const out = new Uint8Array(canonical.length);
  for (let i = 0; i < canonical.length; i++) {
    out[i] = canonical.charCodeAt(i) & 0xff;
  }
  return out;
}

/**
 * Deterministic 64-bit non-cryptographic hash:
 * FNV-1a 64-bit followed by SplitMix64 finalizer.
 *
 * Identical across JS (BigInt), Kotlin (ULong), Swift (UInt64), Python, Go.
 *
 * @param {Uint8Array} bytes
 * @returns {bigint} unsigned 64-bit integer
 */
export function hash64(bytes) {
  let h = FNV1A_64_OFFSET;
  for (let i = 0; i < bytes.length; i++) {
    h ^= BigInt(bytes[i]);
    h = (h * FNV1A_64_PRIME) & MASK64;
  }
  // SplitMix64 finalizer for strong avalanche on low-entropy/sequential MACs
  h ^= h >> 30n;
  h = (h * 0xbf58476d1ce4e5b9n) & MASK64;
  h ^= h >> 27n;
  h = (h * 0x94d049bb133111ebn) & MASK64;
  h ^= h >> 31n;
  return h & MASK64;
}

/**
 * Count leading zeros in an unsigned BigInt of bit-width `width` (1..64),
 * then return rho = clz + 1 (1-based position of first 1-bit).
 *
 * @param {bigint} value
 * @param {number} width
 * @returns {number}
 */
export function rho64(value, width) {
  if (value === 0n) return width + 1;
  let clz = 0;
  for (let bit = BigInt(width - 1); bit >= 0n; bit--) {
    if ((value >> bit) & 1n) break;
    clz += 1;
  }
  return clz + 1;
}

/**
 * HyperLogLog bias-correction constant alpha_m (Flajolet et al. 2007).
 *
 * @param {number} m
 * @returns {number}
 */
function alphaForM(m) {
  if (m === 16) return 0.673;
  if (m === 32) return 0.697;
  if (m === 64) return 0.709;
  return 0.7213 / (1.0 + 1.079 / m);
}

/**
 * HyperLogLog cardinality estimator (64-bit hash, 1 byte per register).
 */
export class HyperLogLog {
  /**
   * @param {number} [precision=11] Integer in [4, 16]. m = 2^precision registers.
   */
  constructor(precision = DEFAULT_HLL_PRECISION) {
    if (!Number.isInteger(precision) || precision < 4 || precision > 16) {
      throw new RangeError(`precision must be an integer in [4, 16], got ${precision}`);
    }
    this.precision = precision;
    this.m = 1 << precision;
    this.registers = new Uint8Array(this.m);
  }

  /**
   * Register storage size in bytes (1 byte per register).
   * @returns {number}
   */
  memoryBytes() {
    return this.registers.byteLength;
  }

  /**
   * Serialized sketch size in bytes (1-byte precision header + m register bytes).
   * @returns {number}
   */
  serializedBytes() {
    return 1 + this.registers.byteLength;
  }

  /**
   * Theoretical relative standard error: 1.04 / sqrt(m).
   * @returns {number}
   */
  theoreticalStandardError() {
    return 1.04 / Math.sqrt(this.m);
  }

  /**
   * Clear all registers.
   */
  reset() {
    this.registers.fill(0);
  }

  /**
   * Add a BLE device address (string or raw bytes) to the sketch.
   *
   * @param {string | Uint8Array} deviceAddr
   */
  add(deviceAddr) {
    const bytes = normalizeBleAddress(deviceAddr);
    const h = hash64(bytes);
    const shift = BigInt(64 - this.precision);
    const idx = Number(h >> shift);
    const remMask = (1n << shift) - 1n;
    const w = h & remMask;
    const rank = rho64(w, 64 - this.precision);
    if (rank > this.registers[idx]) {
      this.registers[idx] = rank;
    }
  }

  /**
   * Merge another HyperLogLog sketch of the same precision into this one
   * (element-wise maximum of registers).
   *
   * @param {HyperLogLog} other
   */
  merge(other) {
    if (!(other instanceof HyperLogLog)) {
      throw new TypeError('other must be an instance of HyperLogLog');
    }
    if (other.precision !== this.precision) {
      throw new RangeError(
        `precision mismatch: cannot merge p=${other.precision} into p=${this.precision}`
      );
    }
    for (let i = 0; i < this.m; i++) {
      if (other.registers[i] > this.registers[i]) {
        this.registers[i] = other.registers[i];
      }
    }
  }

  /**
   * Return estimated number of unique BLE devices observed.
   * Applies LinearCounting small-range correction when raw estimate <= 2.5 * m
   * and empty registers remain.
   *
   * @returns {number}
   */
  estimate() {
    let invSum = 0.0;
    let zeroCount = 0;
    for (let i = 0; i < this.m; i++) {
      const r = this.registers[i];
      if (r === 0) zeroCount += 1;
      invSum += Math.pow(2.0, -r);
    }

    const alpha = alphaForM(this.m);
    const rawEstimate = (alpha * this.m * this.m) / invSum;

    if (rawEstimate <= 2.5 * this.m && zeroCount > 0) {
      return this.m * Math.log(this.m / zeroCount);
    }
    return rawEstimate;
  }

  /**
   * Serialize to compact Uint8Array: [precision, ...registers].
   * @returns {Uint8Array}
   */
  toBytes() {
    const out = new Uint8Array(1 + this.m);
    out[0] = this.precision;
    out.set(this.registers, 1);
    return out;
  }

  /**
   * Deserialize from Uint8Array produced by toBytes().
   * @param {Uint8Array} bytes
   * @returns {HyperLogLog}
   */
  static fromBytes(bytes) {
    if (!(bytes instanceof Uint8Array) || bytes.length < 17) {
      throw new RangeError('invalid serialized HyperLogLog buffer');
    }
    const precision = bytes[0];
    const hll = new HyperLogLog(precision);
    if (bytes.length !== 1 + hll.m) {
      throw new RangeError(
        `expected ${1 + hll.m} bytes for precision ${precision}, got ${bytes.length}`
      );
    }
    hll.registers.set(bytes.subarray(1));
    return hll;
  }
}

/**
 * Map a crowd count estimate to a deterministic crowd level label.
 *
 * @param {number} estimatedCount
 * @param {object} [thresholds]
 * @returns {'LOW' | 'MODERATE' | 'HIGH' | 'PACKED'}
 */
export function classifyCrowdLevel(estimatedCount, thresholds = DEFAULT_CROWD_THRESHOLDS) {
  if (!Number.isFinite(estimatedCount) || estimatedCount < 0) {
    throw new RangeError(`estimatedCount must be finite and >= 0, got ${estimatedCount}`);
  }
  if (estimatedCount >= thresholds.packed) return 'PACKED';
  if (estimatedCount >= thresholds.high) return 'HIGH';
  if (estimatedCount >= thresholds.moderate) return 'MODERATE';
  return 'LOW';
}

/**
 * Per-stage passive BLE crowd aggregator using one HyperLogLog sketch per stage.
 */
export class StageCrowdAggregator {
  /**
   * @param {object} [opts]
   * @param {number} [opts.precision=11]
   * @param {object} [opts.thresholds]
   */
  constructor(opts = {}) {
    this.precision = opts.precision ?? DEFAULT_HLL_PRECISION;
    this.thresholds = { ...DEFAULT_CROWD_THRESHOLDS, ...(opts.thresholds ?? {}) };
    /** @type {Map<string, HyperLogLog>} */
    this.stages = new Map();
  }

  /**
   * Ensure a stage sketch exists and return it.
   * @param {string} stageId
   * @returns {HyperLogLog}
   */
  getOrCreateStage(stageId) {
    if (typeof stageId !== 'string' || stageId.trim().length === 0) {
      throw new RangeError('stageId must be a non-empty string');
    }
    let sketch = this.stages.get(stageId);
    if (!sketch) {
      sketch = new HyperLogLog(this.precision);
      this.stages.set(stageId, sketch);
    }
    return sketch;
  }

  /**
   * Record a passively observed BLE device address at a given stage.
   *
   * @param {string} stageId
   * @param {string | Uint8Array} deviceAddr
   */
  observe(stageId, deviceAddr) {
    this.getOrCreateStage(stageId).add(deviceAddr);
  }

  /**
   * Merge an external HLL sketch (e.g., from another device or time slice) into a stage.
   *
   * @param {string} stageId
   * @param {HyperLogLog} sketch
   */
  mergeStageSketch(stageId, sketch) {
    this.getOrCreateStage(stageId).merge(sketch);
  }

  /**
   * Estimate unique crowd count and level for a single stage.
   *
   * @param {string} stageId
   * @returns {{ stageId: string, estimatedCount: number, crowdLevel: string, memoryBytes: number }}
   */
  estimateStage(stageId) {
    const sketch = this.stages.get(stageId);
    if (!sketch) {
      return {
        stageId,
        estimatedCount: 0,
        crowdLevel: classifyCrowdLevel(0, this.thresholds),
        memoryBytes: 0,
      };
    }
    const estimatedCount = Math.round(sketch.estimate());
    return {
      stageId,
      estimatedCount,
      crowdLevel: classifyCrowdLevel(estimatedCount, this.thresholds),
      memoryBytes: sketch.memoryBytes(),
    };
  }

  /**
   * Return sorted per-stage estimates.
   */
  estimateAllStages() {
    return Array.from(this.stages.keys())
      .sort()
      .map((stageId) => this.estimateStage(stageId));
  }

  /**
   * Estimate total deduplicated unique devices across all stages via HLL union.
   *
   * @returns {{ estimatedCount: number, crowdLevel: string, stageCount: number, totalMemoryBytes: number }}
   */
  estimateTotalUnique() {
    const union = new HyperLogLog(this.precision);
    let totalMemoryBytes = 0;
    for (const sketch of this.stages.values()) {
      union.merge(sketch);
      totalMemoryBytes += sketch.memoryBytes();
    }
    const estimatedCount = Math.round(union.estimate());
    return {
      estimatedCount,
      crowdLevel: classifyCrowdLevel(estimatedCount, this.thresholds),
      stageCount: this.stages.size,
      totalMemoryBytes,
    };
  }
}
