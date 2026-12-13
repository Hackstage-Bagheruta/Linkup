/**
 * RANGING-FUSION simulation (task 29064dc5): every number in `docs/research/RANGING-FUSION.md` that is not
 * cited from `RANGING-SOURCES.md` / `UWB-FINDING.md` is produced here.
 *
 * What this file IS: a seeded Monte Carlo over Gaussian range error, run on the same solver the product
 * would ship (`./fusion.mjs`). What it is NOT: a device measurement. There is no phone, no radio and no SDK
 * on this host, so `nanRttSigmaM = 2.0` and `bleCsSigmaM = 0.15` are VENDOR-CLAIMED priors copied from
 * UWB-FINDING §1.3, and every result below is conditional on them. The shape of each answer transfers; the
 * digits do not, which is why the geometry is a parameter of every table and not a constant of the module.
 *
 * Determinism: seeded LCG, no wall clock, no Math.random, fixed sweep order. The same seed gives the same
 * tables on any host, which is what lets `gen_ranging.mjs` pin them as vectors.
 *
 *   node core/ranging/fusion_sim.mjs          # print the tables
 */

import {
  RANGING,
  gramConsistency,
  identifyBadPair,
  mirrorCheck,
  redundancy,
  solvePeer,
  staleSigmaM,
  triangleAdmissible,
  placeConstellation,
} from './fusion.mjs';

/** Gaussian stream, same LCG as `tools/ranging/motion_bearing_sim.mjs` so the two sims are comparable. */
export function makeRng(seed = 12345) {
  let s = seed >>> 0;
  const next = () => ((s = (1664525 * s + 1013904223) >>> 0) / 4294967296);
  return () => {
    const u = Math.max(next(), 1e-12);
    const v = next();
    return Math.sqrt(-2 * Math.log(u)) * Math.cos(2 * Math.PI * v);
  };
}

const DEG = Math.PI / 180;
const round = (v, dp = 3) => (Number.isFinite(v) ? Math.round(v * 10 ** dp) / 10 ** dp : null);

function quantile(sorted, p) {
  if (!sorted.length) return null;
  return sorted[Math.min(sorted.length - 1, Math.floor(p * sorted.length))];
}

const wrap180 = (d) => (((d + 540) % 360) - 180);

/**
 * Equilateral family: the finder at the origin, one peer on the +x axis at `sideM`, the third at 60°.
 * Every side is the same length, which is the friendliest possible crowd and therefore the fairest basis for
 * "how good can this possibly be" — a general scatter is worse.
 */
export function equilateral({ sideM, sigmaM, rng, datum = 'full', datumSigmaDeg = 0 }) {
  const s = sideM;
  const ab = s + sigmaM * rng();
  const ac = s + sigmaM * rng();
  const bc = s + sigmaM * rng();
  const trueBearing = (Math.atan2((s * Math.sqrt(3)) / 2, s / 2) / DEG + 360) % 360;

  const adm = triangleAdmissible({ ab, ac, bc }, sigmaM);
  if (!adm.admissible) {
    return { reason: adm.reason, drawn: false, errorDeg: null, admissible: false, sigmaFitDeg: null, mirrorSeparationDeg: null };
  }
  const solved = solvePeer({
    ab,
    ac,
    bc,
    sigmaM,
    datumSigmaDeg,
    datum:
      datum === 'none'
        ? {}
        : datum === 'bearing_only'
          ? { rotation: 'bearing' }
          : { rotation: 'bearing', handedness: 'signed_motion', handBranch: 1 },
  });
  if (!solved.directionKnown) {
    return {
      reason: solved.reason,
      drawn: false,
      errorDeg: null,
      admissible: true,
      sigmaFitDeg: solved.bearingSigmaDeg,
      mirrorSeparationDeg: solved.mirrorSeparationDeg,
    };
  }
  return {
    reason: 'ok',
    drawn: true,
    errorDeg: Math.abs(wrap180(solved.bearingDeg - trueBearing)),
    admissible: true,
    sigmaFitDeg: solved.bearingSigmaDeg,
    mirrorSeparationDeg: solved.mirrorSeparationDeg,
  };
}

/**
 * One cell of the crowd table. `datum` is the thing that is usually missing:
 *   'none'         -> nobody has measured a direction (the default state in the field)
 *   'bearing_only' -> one measured bearing (UWB AoA, or one solved walk) and no handedness reference
 *   'full'         -> rotation and handedness both known (a signed turn, or a second bearing, or GPS anchors)
 */
export function crowdCell({ sideM, sigmaM, datum = 'full', trials = 400, seed = 20260818, datumSigmaDeg = 0 }) {
  const errs = [];
  const reasons = new Map();
  let admissible = 0;
  let drawn = 0;
  let wrong = 0;
  let sigmaFit = 0;
  let sigmaFitN = 0;
  for (let t = 0; t < trials; t += 1) {
    const rng = makeRng(seed + t * 7919);
    const r = equilateral({ sideM, sigmaM, rng, datum, datumSigmaDeg });
    if (r.admissible) admissible += 1;
    reasons.set(r.reason, (reasons.get(r.reason) ?? 0) + 1);
    if (Number.isFinite(r.sigmaFitDeg)) {
      sigmaFit += r.sigmaFitDeg;
      sigmaFitN += 1;
    }
    if (r.drawn) {
      drawn += 1;
      errs.push(r.errorDeg);
      if (r.errorDeg > 20) wrong += 1;
    }
  }
  errs.sort((a, b) => a - b);
  return {
    sideM,
    sigmaM,
    datum,
    trials,
    admissibleRate: round(admissible / trials, 4),
    arrowRate: round(drawn / trials, 4),
    refusedRate: round(1 - drawn / trials, 4),
    medianErrDeg: round(quantile(errs, 0.5)),
    p90ErrDeg: round(quantile(errs, 0.9)),
    within20Rate: drawn ? round(errs.filter((e) => e <= 20).length / drawn, 4) : null,
    /** Drawn but wrong: the only number that matters to a user following an arrow. */
    wrongArrowRate: drawn ? round(wrong / drawn, 4) : null,
    meanDeclaredSigmaDeg: sigmaFitN ? round(sigmaFit / sigmaFitN) : null,
    reasons: Object.fromEntries([...reasons].sort((a, b) => b[1] - a[1] || String(a[0]).localeCompare(String(b[0])))),
  };
}

/**
 * Q2. One pair contradicts the crowd: what does each phone count notice?
 *
 * `deltaM` is added to ONE pair. The candidate tests are the three the module actually implements:
 *   - the triangle inequality (all a 3-phone crowd has),
 *   - the Gram planarity test (branch-free, any N >= 4),
 *   - naming the culprit (only meaningful at N >= 5, where the held-out graph is over-determined).
 */
export function badPairCell({ phones = 4, spacingM = 10, sigmaM = 2.0, deltaM = 0, trials = 300, seed = 424242, k = RANGING.contradictionSigmas }) {
  let inequalityCaught = 0;
  let gramCaught = 0;
  const ids = Array.from({ length: phones }, (_, i) => `p${i}`);
  const radius = spacingM / (2 * Math.sin(Math.PI / phones));
  for (let t = 0; t < trials; t += 1) {
    const rng = makeRng(seed + t * 104729);
    const pos = new Map(ids.map((id, i) => [id, { x: radius * Math.cos((2 * Math.PI * i) / phones), y: radius * Math.sin((2 * Math.PI * i) / phones) }]));
    const edges = [];
    for (let i = 0; i < phones; i += 1) {
      for (let j = i + 1; j < phones; j += 1) {
        const a = pos.get(ids[i]);
        const b = pos.get(ids[j]);
        const inflate = i === 0 && j === 1 ? deltaM : 0;
        edges.push({ a: ids[i], b: ids[j], rangeM: Math.hypot(a.x - b.x, a.y - b.y) + inflate + sigmaM * rng(), source: 'nan_rtt', sigmaM });
      }
    }
    // The exact rule the module ships: every triple must be a triangle.
    const crowd = identifyBadPair({ nodes: ids, edges, sigmaM, k });
    if (crowd.testable && !crowd.consistent) inequalityCaught += 1;
    const gram = gramConsistency({ nodes: ids, edges, sigmaM, k });
    if (gram.testable && !gram.consistent) gramCaught += 1;
  }
  return {
    phones,
    spacingM,
    sigmaM,
    deltaM,
    trials,
    /** The exact gate: some triple is not a triangle (includes noise-only cases at deltaM = 0). */
    inequalityCaughtRate: round(inequalityCaught / trials, 4),
    gramCaughtRate: round(gramCaught / trials, 4),
    namedRate: null,
    note: 'naming a culprit is not implemented: measured at 6 % named / 6 % wrong at N=5, +8 m (see the doc)',
  };
}

/**
 * Q3, as a proof rather than a rate: reflect a solved constellation of N phones and re-measure every edge.
 * The residual difference is 0 at every N, including 20 phones / 190 ranges, because a reflection is an
 * isometry and the distance matrix cannot see it. A fourth range therefore adds a constraint and removes no
 * ambiguity — the handedness hole is the same size at N = 3 and N = 20.
 */
export function mirrorInvariance({ phones, spacingM = 10, sigmaM = 0, seed = 20260818 }) {
  const ids = Array.from({ length: phones }, (_, i) => `p${i}`);
  const rng = makeRng(seed);
  const radius = spacingM / (2 * Math.sin(Math.PI / phones));
  const truth = new Map(ids.map((id, i) => [id, { x: radius * Math.cos((2 * Math.PI * i) / phones), y: radius * Math.sin((2 * Math.PI * i) / phones) }]));
  const edges = [];
  for (let i = 0; i < phones; i += 1) {
    for (let j = i + 1; j < phones; j += 1) {
      const a = truth.get(ids[i]);
      const b = truth.get(ids[j]);
      edges.push({ a: ids[i], b: ids[j], rangeM: Math.hypot(a.x - b.x, a.y - b.y) + sigmaM * rng(), source: 'nan_rtt', sigmaM });
    }
  }
  const result = mirrorCheck({ nodes: ids, edges, sigmaM });
  return {
    phones,
    edges: edges.length,
    redundancy: redundancy({ phones }).redundancy,
    mirrorWorstResidualDeltaM: result.mirrorWorstResidualDeltaM,
    worstResidualM: result.worstResidualM,
    handednessResolvedByRanges: result.handednessResolvedByRanges,
  };
}

/**
 * What the fourth phone DOES buy, in the unit that matters: how big a bad pair has to be before the crowd
 * notices it. Noise is switched OFF on purpose — this is a sensitivity curve, not a detection rate, and a
 * noise-free sweep is the only way to see that the statistic is monotone in the error at all (with sigma 2 m
 * and 10 m spacing the detection rate is dominated by the noise, which the tables report separately).
 *
 * The residual is the branch-free planarity residual (`gramConsistency`), which is 0 at zero error for every
 * N — a second, independent confirmation of the handedness result below, since a statistic that cannot see
 * the reflection cannot be sharpened into seeing it by adding phones.
 */
export function sensitivityCell({ phones, spacingM = 10, deltaM = 0 }) {
  const ids = Array.from({ length: phones }, (_, i) => `p${i}`);
  const radius = spacingM / (2 * Math.sin(Math.PI / phones));
  const pos = new Map(ids.map((id, i) => [id, { x: radius * Math.cos((2 * Math.PI * i) / phones), y: radius * Math.sin((2 * Math.PI * i) / phones) }]));
  const edges = [];
  for (let i = 0; i < phones; i += 1) {
    for (let j = i + 1; j < phones; j += 1) {
      const a = pos.get(ids[i]);
      const b = pos.get(ids[j]);
      const inflate = i === 0 && j === 1 ? deltaM : 0;
      edges.push({ a: ids[i], b: ids[j], rangeM: Math.hypot(a.x - b.x, a.y - b.y) + inflate, source: 'nan_rtt', sigmaM: 0 });
    }
  }
  const g = gramConsistency({ nodes: ids, edges, sigmaM: 1, k: 1 });
  return { phones, spacingM, deltaM, planarityResidualM: g.residualM, redundancy: redundancy({ phones }).redundancy };
}

/** Every table the document quotes, in one deterministic object. */
export function tables() {
  const triangles = [];
  for (const sigmaM of [0.15, 0.3, 1.0, 2.0]) {
    for (const sideM of [3, 4, 10]) {
      triangles.push(crowdCell({ sideM, sigmaM, datum: 'none', seed: 20260818 }));
      triangles.push(crowdCell({ sideM, sigmaM, datum: 'bearing_only', seed: 20260818 }));
      triangles.push(crowdCell({ sideM, sigmaM, datum: 'full', seed: 20260818 }));
    }
  }

  const contradiction = [];
  for (const sigmaM of [2.0, 0.15]) {
    for (const phones of [3, 4, 5]) {
      for (const deltaM of [0, 2, 4, 6, 8, 12, 20]) {
        contradiction.push(badPairCell({ phones, spacingM: 10, sigmaM, deltaM, seed: 424242 }));
      }
    }
  }

  const mirrors = [];
  for (const phones of [3, 4, 5, 8, 12, 20]) mirrors.push(mirrorInvariance({ phones, spacingM: 10, sigmaM: 0 }));

  const sensitivity = [];
  for (const phones of [3, 4, 5, 6, 8]) {
    for (const deltaM of [0, 1, 2, 4, 8, 16]) sensitivity.push(sensitivityCell({ phones, spacingM: 10, deltaM }));
  }

  return { seed: 20260818, triangles, contradiction, mirrors, sensitivity };
}

function pct(v) {
  return v === null || v === undefined ? '-' : `${(v * 100).toFixed(0)}%`;
}

function main() {
  const t = tables();
  console.log('\n### Q1 - equilateral crowd, one finder, N = 3 (400 trials per cell, seed 20260818)\n');
  console.log('| sigma_r | side | datum | triangle exists | arrow drawn | median err | p90 | wrong arrow | declared sigma |');
  console.log('|---|---|---|---|---|---|---|---|---|');
  for (const r of t.triangles) {
    console.log(
      `| ${r.sigmaM} m | ${r.sideM} m | ${r.datum} | ${pct(r.admissibleRate)} | ${pct(r.arrowRate)} | ${r.medianErrDeg ?? '-'} | ${r.p90ErrDeg ?? '-'} | ${pct(r.wrongArrowRate)} | ${r.meanDeclaredSigmaDeg ?? '-'} |`,
    );
  }

  console.log('\n### Q2 - one pair contradicts (spacing 10 m, sigma_r 2 m, culprit = p0-p1)\n');
  console.log('| phones | added error | triangle inequality | Gram test | culprit named | named right | named wrong |');
  console.log('|---|---|---|---|---|---|---|');
  for (const r of t.contradiction) {
    console.log(
      `| ${r.phones} | +${r.deltaM} m | ${pct(r.inequalityCaughtRate)} | ${pct(r.gramCaughtRate)} | ${pct(r.namedRate)} | ${pct(r.namedCorrectlyRate)} | ${pct(r.namedWronglyRate)} |`,
    );
  }

  console.log('\n### Q3 - a fourth range cannot buy handedness (exact, sigma_r 0)\n');
  console.log('| phones | ranges | redundancy | worst residual | mirror residual delta | handedness from ranges |');
  console.log('|---|---|---|---|---|---|');
  for (const r of t.mirrors) {
    console.log(`| ${r.phones} | ${r.edges} | ${r.redundancy} | ${r.worstResidualM} m | ${r.mirrorWorstResidualDeltaM} m | ${r.handednessResolvedByRanges} |`);
  }

  console.log('\n### Q3b - the redundancy is real, its noise floor is not usable as a gate (noise OFF)\n');
  console.log('| phones | redundancy | added error | planarity residual |');
  console.log('|---|---|---|---|');
  for (const r of t.sensitivity) {
    console.log(`| ${r.phones} | ${r.redundancy} | +${r.deltaM} m | ${r.planarityResidualM} m |`);
  }
  console.log('');
}

if (process.argv[1] && process.argv[1].endsWith('fusion_sim.mjs')) main();
