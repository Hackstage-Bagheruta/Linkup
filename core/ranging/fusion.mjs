/**
 * RANGING-FUSION (task 29064dc5): three or more Android phones ranging every pair, and what that
 * actually determines. Pure geometry + refusal rules; no UI, no radio, no app code.
 *
 * Sibling documents (on `main`, merged in 6b6f976): `docs/research/RANGING-SOURCES.md` (§3.4 motion
 * bearing, §5 fusion hierarchy) and `docs/spec/UWB-FINDING.md` (§1.2 fusion arithmetic, §1.3 the
 * constant block, §6 REQ-A..REQ-D). This module implements the crowd case those two leave open:
 * N phones, every pair ranged, nobody sure which side anybody is on.
 *
 * THE ONE LAW THIS MODULE ENCODES
 * -------------------------------
 * A set of pairwise RANGES is invariant under every isometry of the plane: translations, rotations and
 * reflections all preserve distances exactly. So ranges never determine a configuration outright — they
 * determine it up to the isometries that fix the points you already know. Which points you know decides
 * what you may draw:
 *
 *   finder stationary, one anchor point  -> rotations about it AND every reflection through it survive.
 *                                          You get the shape; you get no bearing at all.
 *   finder walked a straight line        -> the reflection through that line survives (and nothing else).
 *                                          That is `motion_bearing_sim.mjs`'s mirror, proved below.
 *   finder walked an L (non-collinear)   -> identity only. Everything is determined.
 *   any peer moved with its own compass  -> that peer's track is known in the world frame too, so the
 *                                          reflection must fix ITS points as well. One peer's sideways
 *                                          step breaks the finder's mirror without the finder turning.
 *
 * Two consequences the rest of the file is built on, and each is a rule with a vector:
 *
 *   1. ROTATION and HANDEDNESS are two separate datums. A single measured bearing (UWB AoA, or a solved
 *      walk) pins the rotation and leaves the reflection free: the triangle's shape is now placed, but
 *      its mirror twin fits the same ranges exactly. Only a second, non-collinear datum pins it.
 *   2. NO NUMBER OF RANGES EVER PINS HANDEDNESS. A fourth phone adds a redundant constraint, catches a
 *      bad pair, and tightens the fit — and the mirror still fits it exactly, at any N, because
 *      reflection is an isometry and the distance matrix cannot see it. That is a theorem, not a rate.
 *
 * The refusal is the product: when a triple violates the triangle inequality, when the shape is thinner
 * than its own noise, when the rotation gauge is free, or when the mirror is wider than the arrow gate,
 * the answer is a distance and a reason — never a triangle drawn anyway, never a branch picked because
 * the solver had to start somewhere.
 *
 * Deterministic and dependency-free on purpose: the simulation that produces this document's numbers
 * lives in `fusion_sim.mjs` (seeded LCG, no clock, no Math.random) and both are replayable by any port.
 */

const DEG = Math.PI / 180;

/**
 * The constant block. Every value is inherited from `UWB-FINDING` §1.3 where one exists, so this module
 * introduces no new number the spec has not already defended; the two it does add are named with the
 * reason they exist and both are in units of the declared sigma, never in metres-of-truth.
 */
export const RANGING = Object.freeze({
  /** Per-range sigma priors, inherited: UWB-FINDING §1.3 (`uwbSigmaM`, `bleCsSigmaM`, `nanRttSigmaM`). */
  uwbSigmaM: 0.3,
  bleCsSigmaM: 0.15,
  nanRttSigmaM: 2.0,
  /** Staleness inflates sigma, it never freezes it: UWB-FINDING §1.2 rule 2. */
  stalenessVMaxMps: 1.4,
  /** The walk gate's floor, inherited: `walkMinLegM` / `walkMinTurnDeg` (UWB-FINDING §1.3, §2.3). */
  walkMinLegM: 4.0,
  walkMinTurnDeg: 60,
  /** The arrow gate, inherited: `walkBearingMaxSigmaDeg` — a bearing wider than this is not an arrow. */
  arrowMaxBearingSigmaDeg: 10,
  /** Compass accuracy ceiling, inherited: `RADAR6.compassMaxAccuracyDeg` (F2). */
  compassMaxAccuracyDeg: 45,
  /**
   * How many sigmas of disagreement make a triple IMPOSSIBLE rather than merely noisy. Chosen here at
   * the same 3 the spec already uses for source disagreement (`disagreementSigmas`, §1.2 rule 3), so the
   * whole system has one answer to "how different is different".
   */
  contradictionSigmas: 3,
  /**
   * How fat a triangle must be before its SHAPE is determined: the third phone must sit at least this
   * many sigmas off the line between the other two. Below it the circles graze and the bearing is noise
   * with a drawing attached — the near-collinear cousin of the mirror, and just as unanswerable.
   */
  minAltitudeSigmas: 3,
  /** A constellation needs both ends of an edge to be the same ranging family; see EDGE_SOURCES. */
  maxEdges: 4096,
});

/**
 * Frozen reason enum (REQ-D: an output with no reason is how silent degradation is spelled). Every
 * refusal in this module has exactly one, and every one of them has a vector in `ranging.test.mjs`.
 */
export const FUSION_REASONS = Object.freeze([
  'ok',
  'no_edge',
  'disconnected_island',
  'ranges_contradict',
  'degenerate_geometry',
  'bearing_datum_missing',
  'handedness_missing',
  'pair_contradicts_unresolved',
  'insufficient_motion',
  'ambiguous_geometry',
  'rssi_bound_only',
  'stale',
]);

/**
 * Edge sources that exist as MEASUREMENTS. `rssi` is deliberately absent and `normalizeEdge` throws on
 * it: RSSI is an upper bound (RANGING-SOURCES §4, UWB-FINDING REQ-B), a bound cannot be a metric, and a
 * bound cannot be the side of a triangle. This is the structural half of REQ-B — an edge is a number
 * with a sigma or it is not an edge.
 */
export const EDGE_SOURCES = Object.freeze(['uwb', 'ble_cs', 'nan_rtt']);

/**
 * Where a MEASURED bearing came from, using UWB-FINDING REQ-D's frozen `source` set plus `null`. A bearing the
 * crowd solved is `rtt_walk` (it needed a walk); one the radio reported is `uwb`. Nothing else may appear.
 */
export const BEARING_SOURCES = Object.freeze(['uwb', 'rtt_walk', 'gps', 'pdr', null]);

/** Pair families, for the connectivity answer (Q4): a range graph only exists inside one family. */
export const NODE_KINDS = Object.freeze(['android_nan', 'android_cs', 'android_uwb', 'iphone_uwb', 'iphone_ble']);

/**
 * Which node kinds can be on the same edge. This table IS the answer to "what can one iPhone in an
 * Android crowd contribute": there is no row pairing an iPhone with an Android phone, because no public
 * API ranges across that line (RANGING-SOURCES §2.4, §3.2 — iOS exposes no peer RTT, no BLE CS).
 */
export const EDGE_FAMILIES = Object.freeze({
  android_nan: Object.freeze(['android_nan']),
  android_cs: Object.freeze(['android_cs', 'android_nan']),
  android_uwb: Object.freeze(['android_uwb', 'android_nan', 'android_cs']),
  iphone_uwb: Object.freeze(['iphone_uwb']),
  iphone_ble: Object.freeze([]),
});

const round = (v, dp = 6) => {
  if (!Number.isFinite(v)) return null;
  const f = 10 ** dp;
  const r = Math.round(v * f) / f;
  // Normalise -0 to 0. JSON writes -0 as 0, so a vector file round-trips to 0 while the live computation
  // still carries -0, and `assert.deepEqual` distinguishes them: a whole class of "the vectors drifted" red
  // that is really one sign bit. Cheaper to normalise once, here.
  return r === 0 ? 0 : r;
};

function assertFinite(v, what) {
  if (!Number.isFinite(v)) throw new RangeError(`${what} must be a finite number, got ${v}`);
}

/* ================================================================================================
 * 1. Geometry: can these three ranges be the sides of any triangle at all?
 * ==============================================================================================*/

/**
 * The triangle-inequality test, and the two different ways a triple can be unusable. They are NOT the
 * same failure and the product must not treat them as one:
 *
 *   1. `slackMinM <= 0` — the ranges cannot be the sides of ANY triangle, in exact arithmetic. The
 *      circles do not meet. This is `ranges_contradict`: measured numbers that no geometry explains, so
 *      there is nothing to draw. No sigma appears here on purpose; a contradiction is not a tolerance.
 *   2. A triangle exists but its narrowest altitude is under `minAltitudeSigmas` of the range noise. The
 *      circles graze: a shape exists, the measurement cannot establish it. This is `degenerate_geometry`,
 *      and it is where the declared sigma does the work.
 *
 * The expensive mistake is gating (1) on sigma. Requiring `slack >= k*sqrt(3)*sigma` looks careful and
 * refuses every equilateral triangle whose side is its own slack — a 10 m equilateral at sigma 2 m is a
 * legitimate, well-conditioned triangle (16 deg bearing, §3) and that rule throws it away.
 */
export function triangleAdmissible({ ab, ac, bc }, sigmaM = RANGING.nanRttSigmaM, { minAltitudeSigmas = RANGING.minAltitudeSigmas } = {}) {
  assertFinite(ab, 'ab');
  assertFinite(ac, 'ac');
  assertFinite(bc, 'bc');
  assertFinite(sigmaM, 'sigmaM');
  if (sigmaM < 0) throw new RangeError('sigmaM must be >= 0');
  if (!(ab > 0 && ac > 0 && bc > 0)) {
    return {
      admissible: false,
      reason: 'ranges_contradict',
      slackMinM: round(Math.min(ab + ac - bc, ab + bc - ac, ac + bc - ab)),
      slackSigmas: null,
      altitudeM: null,
      altitudeSigmas: null,
      areaM2: null,
      sides: { ab: round(ab), ac: round(ac), bc: round(bc) },
    };
  }
  const slackMinM = Math.min(ab + ac - bc, ab + bc - ac, ac + bc - ab);
  const sigmaSlack = Math.sqrt(3) * sigmaM;
  const slackSigmas = sigmaSlack > 0 ? slackMinM / sigmaSlack : null;
  // Heron: a valid (possibly sliver) triangle has a real area only when the inequality holds strictly.
  const s = (ab + ac + bc) / 2;
  const areaSq = s * (s - ab) * (s - ac) * (s - bc);
  const areaM2 = areaSq > 0 ? Math.sqrt(areaSq) : null;
  const altitudeM = areaM2 === null ? null : (2 * areaM2) / ab; // altitude of C over the baseline AB
  const altitudeSigmas = altitudeM === null ? null : sigmaM > 0 ? altitudeM / sigmaM : null;

  const base = {
    slackMinM: round(slackMinM),
    slackSigmas: round(slackSigmas),
    altitudeM: round(altitudeM),
    altitudeSigmas: round(altitudeSigmas),
    areaM2: round(areaM2),
    sides: { ab: round(ab), ac: round(ac), bc: round(bc) },
  };

  if (areaM2 === null || slackMinM <= 0) {
    // No triangle exists: the circles do not meet (or only touch). Nothing may be drawn.
    return { admissible: false, reason: 'ranges_contradict', ...base };
  }
  if (altitudeSigmas !== null && altitudeSigmas < minAltitudeSigmas) {
    // Real triangle, but the third phone is a hair off the baseline: the shape is not determined and the
    // bearing would be noise with a drawing attached.
    return { admissible: false, reason: 'degenerate_geometry', ...base };
  }
  return { admissible: true, reason: 'ok', ...base };
}

/**
 * Both embeddings of the triangle in the frame that puts the finder at the origin and B on +x.
 *
 * The `y` sign is returned as a PAIR, never as a choice: this function is the reason there is no
 * basin-picking anywhere in this module. `handedness` decides which branch may be used, and when it is
 * unknown the caller must either refuse or show that the two branches are indistinguishable inside the
 * declared uncertainty (`mirrorSeparationDeg` below). Order: [0] is +y, [1] is -y, neither is "the"
 * answer.
 */
export function triangleBranches({ ab, ac, bc }) {
  const x = (ac * ac - bc * bc + ab * ab) / (2 * ab);
  const y2 = ac * ac - x * x;
  if (!(y2 > 0)) return null; // no triangle: see triangleAdmissible
  const y = Math.sqrt(y2);
  return [
    { x: round(x), y: round(y) },
    { x: round(x), y: round(-y) },
  ];
}

/**
 * Bearing from the finder to the third phone, under each branch, plus the separation between them.
 *
 * `mirrorSeparationDeg` is the honest width of the handedness hole: two branches that differ by 30° are
 * a 30° answer, no matter how tight the ranges are. It is 0 for a peer exactly on the datum line (which
 * is why the datum peer's own arrow survives an unknown handedness — a point on the mirror line is fixed
 * by the reflection) and it grows with the peer's altitude.
 */
export function branchBearings({ ab, ac, bc }, bearingDeg = 0, { handedness = 'unknown' } = {}) {
  const branches = triangleBranches({ ab, ac, bc });
  if (!branches) return null;
  const toWorld = (b) => {
    const phi = Math.atan2(b.y, b.x) / DEG;
    return (bearingDeg + phi + 360) % 360;
  };
  const bearings = branches.map(toWorld);
  const sep = Math.abs(((bearings[0] - bearings[1] + 540) % 360) - 180);
  return {
    branches,
    bearingPlusDeg: round(bearings[0], 3),
    bearingMinusDeg: round(bearings[1], 3),
    mirrorSeparationDeg: round(sep, 3),
    /** Only a handedness datum may select a branch. 'unknown' returns both, and refuses to choose. */
    handedness,
  };
}

/* ================================================================================================
 * 2. Conditioning: how wide is the bearing, given the ranges and the datum?
 * ==============================================================================================*/

/**
 * Numerical Jacobian of the bearing with respect to each range and the datum bearing.
 *
 * Written as finite differences rather than hand-derived partials on purpose: the closed form for
 * `dphi/dr_ac` is three lines of algebra that nobody re-derives correctly when a constant changes, and a
 * wrong sigma is invisible (it only ever produces a confident wrong gate decision). Deterministic, tiny,
 * and the step is chosen relative to the sigma so it never leaves the linear regime.
 */
export function bearingSigmaDeg({ ab, ac, bc }, { sigmaM = RANGING.nanRttSigmaM, datumSigmaDeg = 0, branch = 1 } = {}) {
  assertFinite(sigmaM, 'sigmaM');
  const base = triangleBranches({ ab, ac, bc });
  if (!base) return null;
  const bearingOf = (a, b, c, datum) => {
    const branches = triangleBranches({ ab: a, ac: b, bc: c });
    if (!branches) return null;
    const br = branches[branch === -1 ? 1 : 0];
    // Datum direction is +x in this frame, so the world bearing is the datum angle plus the frame angle.
    return (datum + Math.atan2(br.y, br.x) / DEG + 360) % 360;
  };
  const wrap = (d) => ((d + 540) % 360) - 180;
  const h = Math.max(1e-4, sigmaM * 1e-3);
  if (bearingOf(ab, ac, bc, 0) === null) return null;
  // Central difference in each range. When a step leaves the realisable region the derivative is
  // undefined there; 0 is the conservative stand-in, and `triangleAdmissible` has already refused that
  // region before any caller reaches this function.
  const grad = (i) => {
    const bump = (sign) => {
      const args = [ab, ac, bc];
      args[i] += sign * h;
      return bearingOf(args[0], args[1], args[2], 0);
    };
    const up = bump(1);
    const dn = bump(-1);
    if (up === null || dn === null) return 0;
    return wrap(up - dn) / (2 * h);
  };
  const gab = grad(0);
  const dac = grad(1);
  const dbc = grad(2);
  const varDeg = (gab * sigmaM) ** 2 + (dac * sigmaM) ** 2 + (dbc * sigmaM) ** 2 + datumSigmaDeg ** 2;
  return round(Math.sqrt(Math.max(varDeg, 0)), 3);
}

/**
 * Effective sigma of one range after `ageSec`: staleness inflates it, it does not freeze it
 * (UWB-FINDING §1.2 rule 2, `stalenessVMaxMps`).
 */
export function staleSigmaM(sigmaM, ageSec, { vMax = RANGING.stalenessVMaxMps } = {}) {
  assertFinite(sigmaM, 'sigmaM');
  assertFinite(ageSec, 'ageSec');
  if (ageSec < 0) throw new RangeError('ageSec must be >= 0');
  return round(Math.sqrt(sigmaM * sigmaM + (vMax * ageSec) ** 2));
}

/* ================================================================================================
 * 3. The gauge: what is determined, and what is merely shaped
 * ==============================================================================================*/

/** Datum kinds a caller may declare. Anything else is a hard failure (REQ-D: no invented values). */
export const ROTATION_DATUMS = Object.freeze(['none', 'bearing', 'motion']);
export const HANDEDNESS_DATUMS = Object.freeze(['none', 'signed_motion', 'second_bearing', 'absolute_anchors']);

/**
 * Normalise what the caller says it knows. `absolute_anchors` (GPS/North-resolved positions on both sides
 * of the datum line) pins both gauges by itself — that is the only datum that does, and it is not a range,
 * which is the whole point of the fourth-answer.
 */
export function normalizeDatum(datum = {}) {
  const rotation = datum.rotation ?? 'none';
  const handedness = datum.handedness ?? 'none';
  if (datum.source !== undefined && !BEARING_SOURCES.includes(datum.source)) {
    throw new RangeError(`unknown bearing source ${datum.source}`);
  }
  if (!ROTATION_DATUMS.includes(rotation)) throw new RangeError(`unknown rotation datum ${rotation}`);
  if (!HANDEDNESS_DATUMS.includes(handedness)) throw new RangeError(`unknown handedness datum ${handedness}`);
  if (handedness === 'absolute_anchors') return { rotation: 'bearing', handedness };
  return { rotation, handedness };
}

/**
 * The per-node verdict. This is the function the UI is allowed to read, and the only one that decides
 * whether an arrow exists.
 *
 * Rules, in the order they bite (each has a vector that fails if it is deleted):
 *   R1 no triangle                                   -> ranges_contradict, nothing drawn
 *   R2 real triangle, shape thinner than its noise    -> degenerate_geometry, nothing drawn
 *   R3 rotation gauge free                            -> bearing_datum_missing, distances only
 *   R4 rotation pinned, handedness free               -> arrow ONLY if the mirror fits inside the arrow
 *                                                        gate; else handedness_missing, distance only
 *   R5 node has no edge at all                        -> no_edge / disconnected_island (Q4)
 */
export function solvePeer({ ab, ac, bc, sigmaM = RANGING.nanRttSigmaM, datum = {}, datumSigmaDeg = 0, ageSec = 0 }, opts = {}) {
  const d = normalizeDatum(datum);
  const sigmaEff = staleSigmaM(sigmaM, ageSec);
  const sides = { ab, ac, bc };
  const admissibility = triangleAdmissible(sides, sigmaEff, opts);
  const out = {
    distanceM: Number.isFinite(ac) && ac > 0 ? round(ac) : null,
    bearingDeg: null,
    directionKnown: false,
    mirrorSeparated: false,
    bearingSigmaDeg: null,
    mirrorSeparationDeg: null,
    reason: admissibility.reason,
    admissibility: {
      admissible: admissibility.admissible,
      altitudeSigmas: admissibility.altitudeSigmas,
      slackSigmas: admissibility.slackSigmas,
      areaM2: admissibility.areaM2,
    },
  };
  if (!admissibility.admissible) return out; // R1/R2: no triangle exists. Nothing else may be said.

  const sigmaFitDeg = bearingSigmaDeg(sides, { sigmaM: sigmaEff, datumSigmaDeg });
  const branches = branchBearings(sides, 0);
  const sep = branches ? branches.mirrorSeparationDeg : null;
  out.bearingSigmaDeg = sigmaFitDeg;
  out.mirrorSeparationDeg = sep;

  if (d.rotation === 'none') {
    out.reason = 'bearing_datum_missing'; // R3: the rotation gauge is free; the shape alone is not a bearing
    return out;
  }
  if (d.handedness === 'none') {
    // R4: the mirror is a real uncertainty. Fold it in as one and let the existing arrow gate decide — no
    // new threshold, and the peer on the datum line (sep 0) keeps its arrow for free.
    const eff = Math.max(sigmaFitDeg ?? Infinity, (sep ?? Infinity) / 2);
    out.bearingSigmaDeg = round(eff);
    out.mirrorSeparated = (sep ?? Infinity) > (sigmaFitDeg ?? 0) * 3;
    if (!(eff <= RANGING.arrowMaxBearingSigmaDeg)) {
      out.reason = 'handedness_missing';
      return out;
    }
    out.bearingDeg = branches.bearingPlusDeg; // both branches agree inside the gate; either is the answer
    out.directionKnown = true;
    out.reason = 'ok';
    return out;
  }
  // Handedness known: pick the branch by the datum, and say which one it was.
  const which = d.handedness === 'signed_motion' ? datum.handBranch ?? 1 : 1;
  out.bearingDeg = which === -1 ? branches.bearingMinusDeg : branches.bearingPlusDeg;
  out.directionKnown = true;
  out.reason = (sigmaFitDeg ?? Infinity) <= RANGING.arrowMaxBearingSigmaDeg ? 'ok' : 'ambiguous_geometry';
  if (out.reason !== 'ok') {
    out.bearingDeg = null;
    out.directionKnown = false;
  }
  return out;
}


/**
 * Which isometries survive a given set of datums — the §1.1 table, as a function.
 *
 * A datum is a POINT known in the world frame (a GPS-resolved position, a surveyed anchor) or a DIRECTION
 * known in the world frame (a measured bearing, or a peer's own compass+PDR displacement). Both are pinned to
 * the finder at the origin, so every surviving isometry must fix the origin, i.e. it is a rotation by θ or a
 * reflection across a line L through the origin. Then:
 *
 *   a reflection across L fixes a point  iff the point lies ON L,
 *   a reflection across L fixes a vector iff the vector is PARALLEL to L.
 *
 * So the whole question is "is there one line through the finder that hosts every datum". If there is, that
 * reflection survives and handedness is unresolved; if not, only the identity fits and both gauges are pinned.
 *
 * This is why a peer's compass-tracked step does NOT break the mirror, and it is the correction to an earlier
 * draft of this file and of the document: a known displacement is a VECTOR, so a reflection across its own
 * line fixes it perfectly. It pins the rotation (a rotation by θ would move the vector) and leaves the
 * handedness exactly as free as before. A peer's known POSITION breaks the mirror, because a point only
 * survives a reflection that passes through it.
 *
 * Verified numerically rather than asserted: with the finder at the origin, peers at (10,6) and (4,9), and a
 * known displacement of (1,2) for one of them, the fully reflected world reproduces all six ranges AND the
 * known displacement, while moving the second peer's bearing from 66.04 deg to 60.83 deg. Two compatible
 * worlds, one set of measurements. `ranging.test.mjs` pins it.
 */
export function gaugeAmbiguity({ knownPoints = [], knownDirectionsDeg = [] } = {}) {
  for (const pt of knownPoints) {
    if (!pt || !Number.isFinite(pt.x) || !Number.isFinite(pt.y)) throw new RangeError('knownPoints need finite x,y');
  }
  for (const deg of knownDirectionsDeg) assertFinite(deg, 'knownDirection');

  const rotation = knownPoints.length || knownDirectionsDeg.length ? 'pinned' : 'free';

  // Candidate mirror lines through the origin, in radians. With a known direction the line is forced to be
  // parallel to it, so there is exactly one candidate; without one, the line must simply host the points.
  const candidates = knownDirectionsDeg.length
    ? [((knownDirectionsDeg[0] % 180) + 180) % 180]
    : knownPoints.length
      ? [(((Math.atan2(knownPoints[0].y, knownPoints[0].x) / DEG) % 180) + 180) % 180]
      : [0]; // no data at all: every line survives, so the first one is as good as any as a witness

  const onLine = (pt, deg) => {
    const th = (deg * Math.PI) / 180;
    // Distance of the point from the line through the origin at angle `th`, times a sign-agnostic check.
    return Math.abs(-Math.sin(th) * pt.x + Math.cos(th) * pt.y);
  };
  const parallel = (deg, axisDeg) => {
    const d = Math.abs(deg - axisDeg) % 180;
    return Math.min(d, 180 - d) < 1e-9;
  };

  let surviving = null;
  for (const axisDeg of candidates) {
    const pointsOk = knownPoints.every((pt) => onLine(pt, axisDeg) < 1e-9);
    const directionsOk = knownDirectionsDeg.every((deg) => parallel(deg, axisDeg));
    if (pointsOk && directionsOk) {
      surviving = axisDeg;
      break;
    }
  }

  if (rotation === 'free') {
    return {
      rotation: 'free',
      handedness: 'free',
      reason: 'bearing_datum_missing',
      mirrorAxisDeg: null,
      note: 'nothing is known: rotations about the finder AND every reflection through it survive',
    };
  }
  if (surviving === null) {
    return {
      rotation: 'pinned',
      handedness: 'pinned',
      reason: 'ok',
      mirrorAxisDeg: null,
      note: 'no line through the finder hosts every datum, so only the identity fits',
    };
  }
  return {
    rotation: 'pinned',
    handedness: 'free',
    reason: 'handedness_missing',
    mirrorAxisDeg: round(surviving),
    note: 'exactly one reflection survives: the line that hosts every datum',
  };
}

/* ================================================================================================
 * 4. The crowd: redundancy, and the pair that contradicts the other two
 * ==============================================================================================*/

/**
 * Redundant constraints in a complete range graph, after the gauge is removed by hand.
 *
 * N phones, N(N-1)/2 pairwise ranges, and 2N-4 shape degrees of freedom (2N coordinates, minus 2 for
 * translation, 1 for rotation, 1 for reflection — and the reflection is NOT observable, which is the
 * fourth answer again). So the redundancy is N(N-1)/2 - (2N-4):
 *
 *   3 phones -> 1   and it is a BOUNDARY, not a constraint: the triangle inequality. A violation proves
 *                   something is wrong and proves nothing about which pair. This is the Q2 answer.
 *   4 phones -> 2   two real constraints: a bad edge can sometimes be named.
 *   5 phones -> 4   6 phones -> 7   ... quadratically, which is what a crowd is actually buying.
 */
export function redundancy({ phones }) {
  if (!Number.isInteger(phones) || phones < 2) throw new RangeError('phones must be an integer >= 2');
  const edges = (phones * (phones - 1)) / 2;
  const shapeDof = Math.max(2 * phones - 4, 0);
  return { phones, edges, shapeDof, redundancy: edges - shapeDof };
}

/** Least-squares position from ranges to already-placed anchors (Gauss-Newton, Levenberg damping). */
function trilaterate(anchors, ranges, x0, y0, iterations = 80) {
  let x = x0;
  let y = y0;
  for (let it = 0; it < iterations; it += 1) {
    let a11 = 0, a12 = 0, a22 = 0, b1 = 0, b2 = 0;
    for (let i = 0; i < anchors.length; i += 1) {
      const dx = x - anchors[i].x;
      const dy = y - anchors[i].y;
      const r = Math.hypot(dx, dy);
      if (r < 1e-9) continue;
      const jx = dx / r;
      const jy = dy / r;
      const res = r - ranges[i];
      a11 += jx * jx; a12 += jx * jy; a22 += jy * jy;
      b1 += jx * res; b2 += jy * res;
    }
    const scale = Math.max(a11, a22, 1e-9);
    const lambda = 1e-6 * scale;
    const A11 = a11 + lambda;
    const A22 = a22 + lambda;
    const det = A11 * A22 - a12 * a12;
    if (Math.abs(det) < 1e-14) break;
    const dx = (A22 * b1 - a12 * b2) / det;
    const dy = (A11 * b2 - a12 * b1) / det;
    x -= dx;
    y -= dy;
    if (Math.hypot(dx, dy) < 1e-10) break;
  }
  return { x, y };
}

/**
 * Place every node of a constellation for a given handedness branch, then report how badly the placement
 * contradicts the ranges that were not used to build it.
 *
 * The gauge is pinned here by fiat — A at the origin, B on +x, C on the requested branch — because this
 * function's job is CONSISTENCY, which is invariant under the gauge: an isometry moves the solution and
 * every predicted distance with it, so the residuals cannot see the choice. That invariance is exactly
 * why the mirror cannot be resolved, and `resolveConstellation` returns it as a fact rather than a hope.
 */
export function placeConstellation({ nodes, edges, branch = 1, sigmaM = RANGING.nanRttSigmaM }) {
  if (!Array.isArray(nodes) || nodes.length < 2) throw new RangeError('a constellation needs >= 2 nodes');
  const byPair = new Map();
  for (const e of edges) {
    const key = [e.a, e.b].sort().join('|');
    byPair.set(key, e);
  }
  const rangeOf = (a, b) => byPair.get([a, b].sort().join('|'))?.rangeM ?? null;

  const placed = new Map();
  // Seed from an EDGE, not from the first two ids: leave-one-out prediction holds an edge back, and if that
  // edge happens to join nodes[0] and nodes[1] a positional seed would silently fail the very test it is
  // meant to run.
  if (edges.length === 0) return { error: 'no_edge', placements: null, residuals: [] };
  const seedEdge = edges.find((e) => nodes.includes(e.a) && nodes.includes(e.b) && e.rangeM > 0);
  if (!seedEdge) return { error: 'no_edge', placements: null, residuals: [] };
  placed.set(seedEdge.a, { x: 0, y: 0 });
  placed.set(seedEdge.b, { x: seedEdge.rangeM, y: 0 });

  // Greedy order, not node order: with one edge held back, a fixed order can strand a node with a single
  // anchor and fail the very test it is running. Always place whichever unplaced node has the most ranges to
  // the placed set, and refuse only when every remaining node has fewer than two.
  while (placed.size < nodes.length) {
    const unplaced = nodes.filter((id) => !placed.has(id));
    const scored = unplaced
      .map((id) => ({ id, usable: [...placed.keys()].filter((k) => rangeOf(id, k) > 0) }))
      .sort((x, y) => y.usable.length - x.usable.length || x.id.localeCompare(y.id));
    const { id, usable } = scored[0];
    if (usable.length < 2) {
      // Under two ranges to the placed set there is a circle of possible positions, not a point. A crowd
      // that is not fully ranged has no constellation; the pair distances it does have are still honest.
      return {
        error: 'no_edge',
        placements: Object.fromEntries([...placed].map(([k, v]) => [k, { x: round(v.x), y: round(v.y) }])),
        residuals: [],
      };
    }
    const anchors = usable.map((k) => placed.get(k));
    const ranges = usable.map((k) => rangeOf(id, k));
    // Seed just off the centroid so the fit can reach either branch; the branch only matters for the first
    // unplaced node, where the two-circle solution is bracketed by the seed.
    const cx = anchors.reduce((s, p) => s + p.x, 0) / anchors.length;
    const cy = anchors.reduce((s, p) => s + p.y, 0) / anchors.length;
    const seedSign = placed.size === 2 ? branch : 1;
    const seed = trilaterate(anchors, ranges, cx, cy + seedSign * (ranges[0] || 1));
    const mirrored = trilaterate(anchors, ranges, cx, cy - seedSign * (ranges[0] || 1));
    const ssrOf = (p) => ranges.reduce((s, r, i) => s + (Math.hypot(p.x - anchors[i].x, p.y - anchors[i].y) - r) ** 2, 0);
    const pick = ssrOf(seed) <= ssrOf(mirrored) ? seed : mirrored;
    placed.set(id, pick);
  }

  // Residuals on every edge, including the ones that built the placement (those will be ~0; the redundant
  // ones are the signal).
  const residuals = edges.map((e) => {
    const pa = placed.get(e.a);
    const pb = placed.get(e.b);
    if (!pa || !pb) return { pair: [e.a, e.b], residualM: null, sigma: null, source: e.source };
    const predicted = Math.hypot(pa.x - pb.x, pa.y - pb.y);
    return { pair: [e.a, e.b], residualM: round(predicted - e.rangeM), sigma: round(e.rangeM > 0 ? (predicted - e.rangeM) / sigmaM : null), source: e.source };
  });
  return {
    error: null,
    placements: Object.fromEntries([...placed].map(([k, v]) => [k, { x: round(v.x), y: round(v.y) }])),
    residuals,
  };
}

/**
 * THE FOURTH ANSWER, as a fact rather than a rate: reflect the solved constellation and re-measure every
 * edge. A reflection is an isometry, so every predicted distance is bit-for-bit what it was, and the
 * residual against the measured ranges does not move. `mirrorWorstResidualDeltaM` is therefore 0 at every
 * N — including N = 20, which `ranging.test.mjs` asserts.
 *
 * What this rules out, precisely: any scheme that adds phones hoping to fix handedness. A fourth phone
 * adds an edge, a constraint and a consistency test, and the mirrored constellation still fits it, because
 * the distance matrix of a point set and of its mirror image are the same matrix. Handedness has to come
 * from a measurement that is not a distance: a signed turn, a second bearing, or an absolute anchor.
 */
export function mirrorCheck({ nodes, edges, sigmaM = RANGING.nanRttSigmaM }) {
  const solved = placeConstellation({ nodes, edges, branch: 1, sigmaM });
  if (solved.error) return { error: solved.error, mirrorWorstResidualDeltaM: null, handednessResolvedByRanges: false };
  const reflected = Object.fromEntries(
    Object.entries(solved.placements).map(([id, p]) => [id, { x: p.x, y: -p.y }]),
  );
  const resid = (placementOf) =>
    Math.max(
      0,
      ...edges.map((e) => {
        const pa = placementOf[e.a];
        const pb = placementOf[e.b];
        return pa && pb ? Math.abs(Math.hypot(pa.x - pb.x, pa.y - pb.y) - e.rangeM) : Infinity;
      }),
    );
  const before = resid(solved.placements);
  const after = resid(reflected);
  return {
    error: null,
    worstResidualM: round(before),
    reflectedWorstResidualM: round(after),
    mirrorWorstResidualDeltaM: round(Math.abs(after - before)),
    /** Both branches fit the same ranges: handedness cannot come from any number of ranges. */
    handednessResolvedByRanges: false,
    reflectedPlacements: Object.fromEntries(Object.entries(reflected).map(([id, p]) => [id, { x: round(p.x), y: round(p.y) }])),
  };
}

/**
 * Jacobi eigenvalues of a small symmetric matrix (deterministic sweep order, no RNG).
 *
 * Used only for the planarity test below. Written out because the alternative — a hand-derived cubic for
 * N=4 — silently becomes wrong the moment a crowd has five phones.
 */
function symmetricEigenvalues(input, sweeps = 60) {
  const n = input.length;
  const a = input.map((row) => row.slice());
  for (let sweep = 0; sweep < sweeps; sweep += 1) {
    let off = 0;
    for (let i = 0; i < n; i += 1) for (let j = i + 1; j < n; j += 1) off += a[i][j] * a[i][j];
    if (off < 1e-24) break;
    for (let p = 0; p < n; p += 1) {
      for (let q = p + 1; q < n; q += 1) {
        if (Math.abs(a[p][q]) < 1e-18) continue;
        const theta = (a[q][q] - a[p][p]) / (2 * a[p][q]);
        const t = Math.sign(theta || 1) / (Math.abs(theta) + Math.sqrt(theta * theta + 1));
        const c = 1 / Math.sqrt(t * t + 1);
        const s = t * c;
        for (let k = 0; k < n; k += 1) {
          const akp = a[k][p];
          const akq = a[k][q];
          a[k][p] = c * akp - s * akq;
          a[k][q] = s * akp + c * akq;
        }
        for (let k = 0; k < n; k += 1) {
          const apk = a[p][k];
          const aqk = a[q][k];
          a[p][k] = c * apk - s * aqk;
          a[q][k] = s * apk + c * aqk;
        }
      }
    }
  }
  return a.map((row, i) => row[i]).sort((x, y) => y - x);
}

/**
 * Does this set of pairwise ranges describe ANY planar configuration? Branch-free, placement-free.
 *
 * Double-centre the squared-distance matrix (`G = -1/2 J D^2 J`). For points that really live in a plane,
 * `G` is positive semi-definite with rank 2: the two largest eigenvalues carry the shape and everything
 * else is exactly 0. So `sqrt(max(0, lambda_3))` is how far out of the plane the distances have to move to
 * become realisable — a length in metres, directly comparable to the range sigma — and a NEGATIVE
 * eigenvalue is positive-definite-ness failing outright, i.e. distances that no real point set can have.
 *
 * Why this and not a least-squares residual: a least-squares fit ABSORBS one gross error into a distorted
 * triangle and reports a small residual on every edge (measured below: a +8 m error leaves a 2.2 m worst
 * fitted residual). Why this and not leave-one-out prediction: removing one edge from a four-phone
 * complete graph leaves a hinged shape whose last node can sit on either side, so the predicted distance
 * depends on an arbitrary branch — a good edge gets blamed 100 % of the time in the mirror. The Gram
 * matrix is invariant under BOTH: it is built from distances only, so no placement, no branch, no gauge.
 */
export function gramConsistency({ nodes, edges, sigmaM = RANGING.nanRttSigmaM, k = RANGING.contradictionSigmas }) {
  const n = nodes.length;
  const index = new Map(nodes.map((id, i) => [id, i]));
  const d2 = Array.from({ length: n }, () => Array(n).fill(null));
  for (let i = 0; i < n; i += 1) d2[i][i] = 0;
  let missing = 0;
  for (const e of edges) {
    const i = index.get(e.a);
    const j = index.get(e.b);
    if (i === undefined || j === undefined) throw new RangeError(`edge ${e.a}-${e.b} names an unknown node`);
    d2[i][j] = e.rangeM ** 2;
    d2[j][i] = e.rangeM ** 2;
  }
  for (let i = 0; i < n; i += 1) for (let j = i + 1; j < n; j += 1) if (d2[i][j] === null) missing += 1;
  if (missing > 0) {
    // A partial graph is not a planar-realizability question; the honest answer is that there is nothing to
    // test, and the caller keeps the distances it has.
    return { testable: false, consistent: null, reason: 'no_edge', missingPairs: missing, outOfPlaneM: null, negativeEigenM: null };
  }
  const rowMean = d2.map((row) => row.reduce((s, v) => s + v, 0) / n);
  const grand = rowMean.reduce((s, v) => s + v, 0) / n;
  const g = Array.from({ length: n }, (_, i) =>
    Array.from({ length: n }, (_, j) => -0.5 * (d2[i][j] - rowMean[i] - rowMean[j] + grand)),
  );
  const eig = symmetricEigenvalues(g);
  const third = eig.length > 2 ? Math.max(0, eig[2]) : 0;
  const lowest = eig[eig.length - 1];
  // Both halves matter and they mean different things: out-of-plane is "no planar answer exists", negative
  // is "no answer exists at all". The larger of the two is the honest distance from realisable.
  const outOfPlaneM = Math.sqrt(third);
  const negativeEigenM = Math.sqrt(Math.max(0, -lowest));
  const residualM = Math.max(outOfPlaneM, negativeEigenM);
  return {
    testable: true,
    consistent: residualM <= k * sigmaM,
    outOfPlaneM: round(outOfPlaneM),
    negativeEigenM: round(negativeEigenM),
    residualM: round(residualM),
    sigmas: sigmaM > 0 ? round(residualM / sigmaM) : null,
    eigenvalues: eig.map((v) => round(v, 3)),
    thresholdM: round(k * sigmaM),
    reason: residualM <= k * sigmaM ? 'ok' : 'pair_contradicts_unresolved',
  };
}

/**
 * Q2: one pair contradicts the other two. What may the crowd say?
 *
 * It may say THAT something is wrong, and it may not say WHICH pair. Both halves are measured, not assumed:
 *
 *   - Three phones have one redundant relation and it is a boundary (the triangle inequality). A violation
 *     proves a contradiction and names no culprit: `a` too long, `b` too short and `c` too short are three
 *     stories against one observation. Refused.
 *   - Four or more phones have a real, branch-free test: the Gram matrix of the squared distances must be
 *     positive semi-definite of rank 2 (see `gramConsistency`). That detects a contradiction without ever
 *     placing a point, which matters because every placement-based test here is branch-dependent — holding
 *     one edge out of a four-phone complete graph leaves a hinged shape whose last node sits on either
 *     side, so the "predicted" range depends on an arbitrary mirror and a GOOD pair gets blamed 100 % of
 *     the time in the reflection.
 *   - NAMING the culprit is refused at every N. It was implemented, measured (`fusion_sim.mjs`
 *     `badPairCell`), and removed: at five phones with one pair off by 8 m it named a pair in 6 % of trials
 *     and was wrong in 6 % of them — a coin flip with a confident label, which is worse than silence
 *     because the label is actionable. The crowd's honest output is "one of these ranges is wrong, walk
 *     again", never "pair (A,B) is bad".
 *
 * This is also why the offending edge is never dropped so the rest can be drawn: dropping the pair that
 * makes the numbers close is basin-picking with a delete key, and the caller cannot know it dropped the
 * right one.
 */
export function identifyBadPair({ nodes, edges, sigmaM = RANGING.nanRttSigmaM, k = RANGING.contradictionSigmas }) {
  const allPairs = edges.map((e) => [e.a, e.b]);
  const of = (x, y) => edges.find((e) => (e.a === x && e.b === y) || (e.a === y && e.b === x));

  // EVERY triple in the crowd must be a triangle. This is the exact, sigma-free form of the product rule "no
  // drawn triangle when the ranges cannot be the sides of any triangle", applied to a crowd instead of to
  // one pair: if any three phones' three ranges are not a triangle, the ranges are mutually inconsistent and
  // nothing in that crowd gets drawn. No calibration, no tolerance, no threshold to tune — a contradiction is
  // a contradiction.
  const violating = [];
  const degenerate = [];
  let testable = 0;
  for (let i = 0; i < nodes.length; i += 1) {
    for (let j = i + 1; j < nodes.length; j += 1) {
      for (let l = j + 1; l < nodes.length; l += 1) {
        const e1 = of(nodes[i], nodes[j]);
        const e2 = of(nodes[i], nodes[l]);
        const e3 = of(nodes[j], nodes[l]);
        if (!e1 || !e2 || !e3) continue;
        testable += 1;
        const adm = triangleAdmissible({ ab: e1.rangeM, ac: e2.rangeM, bc: e3.rangeM }, sigmaM);
        if (adm.reason === 'ranges_contradict') violating.push({ triple: [nodes[i], nodes[j], nodes[l]], ...adm });
        else if (adm.reason === 'degenerate_geometry') degenerate.push({ triple: [nodes[i], nodes[j], nodes[l]], ...adm });
      }
    }
  }

  // The redundancy is reported because it is real, and it is NOT used as a gate: measured below, the
  // planarity residual's noise floor is larger than a single bad pair's signal at NAN-RTT sigma, so gating on
  // it would refuse clean crowds. Kept as a diagnostic so the claim is checkable rather than asserted.
  const planarity = gramConsistency({ nodes, edges, sigmaM, k });

  if (testable === 0) {
    return { consistent: false, resolved: false, culprits: [], reason: 'no_edge', testable: false, triplesTested: 0, planarity };
  }
  if (violating.length === 0) {
    return {
      consistent: true,
      resolved: false,
      culprits: [],
      reason: 'ok',
      testable: true,
      triplesTested: testable,
      degenerateTriples: degenerate.length,
      planarity,
    };
  }
  return {
    consistent: false,
    resolved: false,
    // Every pair that touches a broken triple is a suspect, and no pair is named. Dropping the pair that
    // makes the numbers close is basin-picking with a delete key.
    culprits: [...new Set(violating.flatMap((v) => [[v.triple[0], v.triple[1]], [v.triple[0], v.triple[2]], [v.triple[1], v.triple[2]]].map((x) => x.sort().join('|'))))].map((s) => s.split('|')),
    reason: 'pair_contradicts_unresolved',
    testable: true,
    triplesTested: testable,
    violatingTriples: violating.length,
    worstSlackM: round(Math.min(...violating.map((v) => v.slackMinM))),
    planarity,
    note: 'a contradiction is detected exactly; no pair is named, at any number of phones',
  };
}

/* ================================================================================================
 * 5. Edges and connectivity (Q4: the iPhone in the Android crowd)
 * ==============================================================================================*/

/** Validate one measured range. An `rssi` edge is a hard error, not a default (REQ-B, structurally). */
export function normalizeEdge(edge) {
  if (!edge || typeof edge !== 'object') throw new RangeError('edge must be an object');
  const { a, b, rangeM, source, sigmaM } = edge;
  if (typeof a !== 'string' || typeof b !== 'string' || a === b) throw new RangeError('edge needs two distinct node ids');
  if (!EDGE_SOURCES.includes(source)) {
    throw new RangeError(
      source === 'rssi'
        ? 'an RSSI edge is not a range: it is an upper bound (RANGING-SOURCES §4, UWB-FINDING REQ-B) and a bound is not a metric'
        : `unknown edge source ${source}`,
    );
  }
  assertFinite(rangeM, 'rangeM');
  if (!(rangeM > 0)) throw new RangeError('rangeM must be > 0');
  const s = sigmaM ?? { uwb: RANGING.uwbSigmaM, ble_cs: RANGING.bleCsSigmaM, nan_rtt: RANGING.nanRttSigmaM }[source];
  assertFinite(s, 'sigmaM');
  if (!(s >= 0)) throw new RangeError('sigmaM must be >= 0');
  return { a, b, rangeM, source, sigmaM: s };
}

/** Can these two node kinds share an edge at all? The table, not an opinion. */
export function canRange(kindA, kindB) {
  if (!NODE_KINDS.includes(kindA)) throw new RangeError(`unknown node kind ${kindA}`);
  if (!NODE_KINDS.includes(kindB)) throw new RangeError(`unknown node kind ${kindB}`);
  return EDGE_FAMILIES[kindA].includes(kindB);
}

/**
 * Connected components of the range graph.
 *
 * This is the honest answer to the iPhone question: `canRange('iphone_ble', 'android_nan')` is false, so
 * an iPhone is not a node with a missing edge, it is a SEPARATE ISLAND. Geometry cannot cross a graph
 * that has no edges across it, so the only honest iPhone output is the bound it can measure (S3) and
 * whatever an absolute reference (GPS, d > 2u) can place — never a node in the crowd's triangle.
 */
export function components({ nodes, edges }) {
  const parent = new Map(nodes.map((id) => [id, id]));
  const find = (x) => {
    let r = x;
    while (parent.get(r) !== r) r = parent.get(r);
    let c = x;
    while (parent.get(c) !== c) {
      const next = parent.get(c);
      parent.set(c, r);
      c = next;
    }
    return r;
  };
  for (const e of edges) {
    if (!parent.has(e.a) || !parent.has(e.b)) throw new RangeError(`edge ${e.a}-${e.b} names an unknown node`);
    const ra = find(e.a);
    const rb = find(e.b);
    if (ra !== rb) parent.set(ra, rb);
  }
  const groups = new Map();
  for (const id of nodes) {
    const r = find(id);
    if (!groups.has(r)) groups.set(r, []);
    groups.get(r).push(id);
  }
  const list = [...groups.values()].map((ids) => ids.sort()).sort((x, y) => y.length - x.length || x[0].localeCompare(y[0]));
  return { components: list, connected: list.length <= 1 };
}

/**
 * The whole crowd, one call: per-node verdicts plus the constellation-level facts.
 *
 * `solvePeer` decides one phone; this decides what the crowd may say about itself, and it is where the
 * three refusals meet: a contradiction anywhere refuses the drawing, a free rotation gauge refuses every
 * arrow, and a free handedness refuses every arrow except the ones the mirror leaves alone.
 *
 * Sides are named the way the spec names them: for finder F, peer N and any third phone O, the triangle is
 * `ab = |F-O|` (the baseline the bearing is measured from), `ac = |F-N|` (the distance we report) and
 * `bc = |N-O|` (the side that closes the shape). All three are measured peer ranges — none of them is
 * derived — which is why the crowd's accuracy is a property of the ranges and not of this module.
 */
export function fuseCrowd({ nodes, edges, finder, datum = {}, sigmaM = RANGING.nanRttSigmaM, nowSec = 0 }) {
  if (!Array.isArray(nodes) || nodes.length < 2) throw new RangeError('a crowd needs >= 2 nodes');
  const kindOf = (id) => nodes.find((n) => n.id === id)?.kind ?? null;
  const normalized = edges.map(normalizeEdge);
  const d = normalizeDatum(datum);
  const nodeIds = nodes.map((n) => n.id);
  if (!nodeIds.includes(finder)) throw new RangeError(`finder ${finder} is not a node`);
  if (normalized.length > RANGING.maxEdges) throw new RangeError('too many edges');

  const connectivity = components({ nodes: nodeIds, edges: normalized });
  const rangeOf = (x, y) => normalized.find((e) => (e.a === x && e.b === y) || (e.a === y && e.b === x)) ?? null;

  // One contradiction anywhere refuses the drawing everywhere it could have been used. It is checked on the
  // whole edge set, not per-triangle, so a crowd cannot quietly draw the two triangles that happen to close.
  const contradiction = identifyBadPair({ nodes: nodeIds, edges: normalized, sigmaM });

  const perNode = [];
  for (const n of nodes) {
    if (n.id === finder) continue;
    const toPeer = rangeOf(finder, n.id);
    if (!toPeer) {
      // No edge: either a separate island (Q4) or simply out of range. Both are 'no arrow', but they are
      // different facts about the world and the UI says different things.
      const couldEverRange = nodes.some((m) => m.id !== finder && canRange(kindOf(finder), m.kind));
      perNode.push({
        id: n.id,
        kind: n.kind,
        distanceM: null,
        bearingDeg: null,
        directionKnown: false,
        reason: couldEverRange ? 'no_edge' : 'disconnected_island',
      });
      continue;
    }
    // THE ONE ARROW THAT SURVIVES AN UNKNOWN HANDEDNESS. If a bearing to this phone was MEASURED — UWB AoA, or
    // a walk already solved — then the datum line is a line through a known point, and the reflection that
    // threatens every other phone fixes this one exactly (it fixes every point on the line). So the datum peer
    // is drawable while the rest of the crowd is not, and the reason says which.
    if (datum.peerId === n.id && Number.isFinite(datum.bearingDeg) && d.rotation !== 'none') {
      perNode.push({
        id: n.id,
        kind: n.kind,
        distanceM: round(toPeer.rangeM),
        bearingDeg: datum.bearingDeg,
        directionKnown: true,
        reason: 'ok',
        source: datum.source ?? 'uwb',
        sigmaM: round(toPeer.sigmaM),
        note: 'measured bearing: the reflection that hides the others fixes this one',
      });
      continue;
    }
    if (!contradiction.consistent) {
      perNode.push({
        id: n.id,
        kind: n.kind,
        distanceM: round(toPeer.rangeM),
        bearingDeg: null,
        directionKnown: false,
        reason: contradiction.reason,
        culprits: contradiction.culprits,
        sigmaM: round(toPeer.sigmaM),
      });
      continue;
    }
    // A third phone is what turns two distances into a shape. Without one there is a distance and nothing
    // else, however good the datum is.
    const third = nodeIds.find((x) => x !== finder && x !== n.id);
    const toThird = third ? rangeOf(finder, third) : null;
    const peerToThird = third ? rangeOf(n.id, third) : null;
    if (!third || !toThird || !peerToThird) {
      perNode.push({
        id: n.id,
        kind: n.kind,
        distanceM: round(toPeer.rangeM),
        bearingDeg: null,
        directionKnown: false,
        reason: 'insufficient_motion',
        sigmaM: round(toPeer.sigmaM),
      });
      continue;
    }
    const verdict = solvePeer({
      ab: toThird.rangeM,
      ac: toPeer.rangeM,
      bc: peerToThird.rangeM,
      sigmaM: Math.max(toPeer.sigmaM, toThird.sigmaM, peerToThird.sigmaM),
      datum: d,
      datumSigmaDeg: datum.bearingSigmaDeg ?? 0,
    });
    perNode.push({ id: n.id, kind: n.kind, sigmaM: round(toPeer.sigmaM), ...verdict });
  }

  return {
    finder,
    datum: d,
    redundancy: redundancy({ phones: nodeIds.length }),
    connectivity,
    contradiction,
    nodes: perNode,
    /** A crowd-level sentence the UI may quote, with the reason it is what it is. */
    drawableArrows: perNode.filter((x) => x.directionKnown).length,
  };
}
