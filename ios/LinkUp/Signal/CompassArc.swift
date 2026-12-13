import Foundation

/// FIND-COMPASS-WRAP-UI (task cf58ecdf): the angle a compass needle is **drawn** at, as opposed to the bearing it
/// means.
///
/// Every producer of a drawn angle — `DirectPinNav.make`, `FindCompass.step`, `CompassDialModel.make` — returns it
/// normalized to `[0, 360)` (`RadarDirectionMath.normalizeDegrees(bearing - heading)`). That is the right value to
/// reason about and the wrong value to animate: when the heading crosses north the model jumps 359 -> 1, and an
/// animator interpolating raw degrees sees a 358-degree move and spins the needle the long way round.
///
/// `CompassArc` keeps the DRAWN value continuous instead: each new target is placed in the 360-degree-periodic class
/// nearest what is already on screen, so a wrap crossing travels the 2 degrees it really is. The bearing itself is
/// never changed, and the result stays inside `[target - 180, target + 180]`, so it cannot drift without bound.
public enum CompassArc {
    /// The value to draw for `targetDegrees`, given the value currently drawn.
    ///
    /// `.nan` when the target is not finite: the caller draws nothing rather than rotating by NaN. A nil or
    /// non-finite `previousDegrees` (first frame, or after a reset) falls back to the normalized target.
    public static func rendered(previousDegrees: Double?, targetDegrees: Double) -> Double {
        guard targetDegrees.isFinite else { return .nan }
        guard let previous = previousDegrees, previous.isFinite else {
            return RadarDirectionMath.normalizeDegrees(targetDegrees)
        }
        return previous + RadarDirectionMath.shortestAngleDelta(from: previous, to: targetDegrees)
    }

    /// How far the needle travels between two drawn values, in degrees — the quantity the wrap bug inflated to 358.
    /// Pure, so "the crossing is 2 degrees, not 358" is a test rather than a comment.
    public static func travelDegrees(from previousDegrees: Double, to drawnDegrees: Double) -> Double {
        guard previousDegrees.isFinite, drawnDegrees.isFinite else { return .nan }
        return abs(drawnDegrees - previousDegrees)
    }
}
