/**
 * BUGHUNT-3: HLL register encoding — hash64 / rho / registers / estimate.
 *
 * reference: core/signal/hll.mjs (hash64 :64, rho64 :87, alphaForM :103, add :?, estimate :204).
 * ios:       ios/LinkUp/Signal/SignalBridge.swift HyperLogLogCrowdEstimator (hash64 :546, rho64 :560,
 *            alphaForM :568, observe :576, estimate :?).
 * android:   android/app/src/main/java/org/linkup/app/signal/HyperLogLog.kt HllHash.hash64 (:76),
 *            rho64 (:90), alphaForM (:115), HyperLogLog.add (:159), estimate (:188).
 *
 * The windowed/display layer (WindowedHll, crowdDisplay) is deliberately out of this file: it is covered by
 * core/signal/traces/windowed_hll_vectors.json and by the ports' own CAL-1 tests.
 */

const MASK64 = (1n << 64n) - 1n;
const FNV_OFFSET = 0xcbf29ce484222325n;
const FNV_PRIME = 0x100000001b3n;
const SPLITMIX_C1 = 0xbf58476d1ce4e5b9n;
const SPLITMIX_C2 = 0x94d049bb133111ebn;

const M64 = (x) => x & MASK64;

/** FNV-1a 64 + SplitMix64 finalizer. All three implementations are byte-identical here. */
export function hash64(bytes) {
  let h = FNV_OFFSET;
  for (const b of bytes) {
    h = M64(h ^ BigInt(b));
    h = M64(h * FNV_PRIME);
  }
  h = M64(h ^ (h >> 30n));
  h = M64(h * SPLITMIX_C1);
  h = M64(h ^ (h >> 27n));
  h = M64(h * SPLITMIX_C2);
  h = M64(h ^ (h >> 31n));
  return h;
}

/** core rho64 → clz over the low `width` bits, 1-based. */
export function coreRho64(value, width) {
  if (value === 0n) return width + 1;
  let clz = 0;
  for (let bit = BigInt(width - 1); bit >= 0n; bit--) {
    if ((value >> bit) & 1n) break;
    clz += 1;
  }
  return clz + 1;
}

/**
 * iOS rho64 (SignalBridge.swift:560): `leadingZeroBitCount - (64 - width)`, then UInt8(...).
 * `leadingZeroBitCount` counts across all 64 bits, so this is only equivalent while the caller has already
 * masked the value to `width` bits (as `add` does). With a stray high bit it returns a value outside
 * 1..width+1 — in Swift, `UInt8(clz + 1)` TRAPS when the result is negative.
 */
export function iosRho64(value, width) {
  if (value === 0n) return width + 1;
  const lz = 64n - BigInt(value.toString(2).length); // leadingZeroBitCount for a 64-bit word
  const clz = Number(lz) - (64 - width);
  return Number(clz) + 1; // UInt8(clz + 1) — negative here means a trap in Swift
}

export function alphaForM(m) {
  if (m === 16) return 0.673;
  if (m === 32) return 0.697;
  if (m === 64) return 0.709;
  return 0.7213 / (1.0 + 1.079 / m);
}

/** Normalizes a BLE address the way all three do (trim, drop ':' and '-', uppercase ASCII). */
export function normalizeBleAddress(s) {
  let out = '';
  for (const ch of s.trim()) {
    if (ch === ':' || ch === '-') continue;
    const c = ch.charCodeAt(0);
    out += c >= 0x61 && c <= 0x7a ? String.fromCharCode(c - 32) : ch;
  }
  return Buffer.from(out, 'utf8');
}

export class Sketch {
  constructor(precision = 11, rho = coreRho64) {
    this.precision = precision;
    this.m = 1 << precision;
    this.registers = new Uint8Array(this.m);
    this.rho = rho;
  }

  add(bytes) {
    const h = hash64(bytes);
    const shift = BigInt(64 - this.precision);
    const idx = Number(h >> shift);
    const w = h & ((1n << shift) - 1n);
    const rank = this.rho(w, Number(shift));
    if (rank > this.registers[idx]) this.registers[idx] = rank;
    return this;
  }

  merge(other) {
    for (let i = 0; i < this.m; i++) if (other.registers[i] > this.registers[i]) this.registers[i] = other.registers[i];
    return this;
  }

  estimate() {
    let invSum = 0;
    let zeroCount = 0;
    for (let i = 0; i < this.m; i++) {
      const r = this.registers[i];
      if (r === 0) zeroCount += 1;
      invSum += 2 ** -r;
    }
    const alpha = alphaForM(this.m);
    const raw = (alpha * this.m * this.m) / invSum;
    if (raw <= 2.5 * this.m && zeroCount > 0) return this.m * Math.log(this.m / zeroCount);
    return raw;
  }

  toBytes() {
    return Buffer.concat([Buffer.from([this.precision]), Buffer.from(this.registers)]);
  }
}
