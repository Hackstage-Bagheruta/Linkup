/**
 * LinkUp Signal Math Module (core/signal/)
 * Pure, phone-free, deterministic signal processing & crowd estimation.
 */

export {
  DEFAULT_KALMAN_CONFIG,
  RssiKalmanFilter,
  rssiToDistanceMeters,
  distanceToProximityBucket,
} from './kalman.mjs';

export {
  DEFAULT_COMPASS_GATE_CONFIG,
  CompassGate,
  normalizeAngleDeg,
  shortestSignedAngleDiffDeg,
  angularDistanceDeg,
  isWithinBearingWindow,
  circularEmaStepDeg,
} from './compass.mjs';

export {
  DEFAULT_HLL_PRECISION,
  DEFAULT_CROWD_THRESHOLDS,
  HyperLogLog,
  StageCrowdAggregator,
  normalizeBleAddress,
  hash64,
  rho64,
  classifyCrowdLevel,
} from './hll.mjs';

export {
  CAL1_CONSTANTS,
  WindowedHll,
  crowdDisplay,
  roundPeople,
  formatThousands,
} from './windowed_hll.mjs';
