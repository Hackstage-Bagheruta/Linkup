import Foundation

/// FIND-COMPASS-WRAP-UI (task `cf58ecdf`, P0): the rendered compass must always take the SHORTER arc.
///
/// # The bug this exists for
///
/// The Find screen feeds an angle straight into `.rotationEffect(.degrees(angle))` with
/// `.animation(_, value: angle)`. SwiftUI interpolates the *number* it is given, and every angle in this app is
/// wrapped into `[0, 360)`. So when the heading crosses north — `359` then `1` — the animation is handed a
/// change of `1 - 359 = -358` and dutifully spins the needle almost a full turn backwards, in 0.3 s, on a phone
/// whose user has not turned at all. The human lead's words: *"it makes a quick 360-degree spin instead of
/// remaining briefly in place"*.
///
/// The fix is to animate a **continuous** angle: an unwrapped value that accumulates the signed shortest delta
/// (`359 -> 1` is `+2`, `1 -> 359` is `-2`) and is allowed to leave `[0, 360)`. The difference between the
/// continuous value and the real angle stays a whole number of turns, which is invisible on screen — `+361°` is
/// the same needle position as `+1°` — while the number the animation sees is small.
///
/// # What this type is, and is not
///
/// Pure arithmetic on `Double`, Foundation only: no SwiftUI, no UIKit, no clock, no state machine. That is what
/// lets `tools/ios/find_compass_shortest_arc_tests.sh` prove the wrap behaviour on a Linux host with no Xcode
/// (`ShortestArcTests.swift`). The one thing it cannot prove is that SwiftUI renders `+361°` where I say it
/// does: that is the device/Xcode half, and the view wiring is `parse`-checked only.
///
/// It changes no heading source, no wire format, no spec vector: `RadarDirectionMath.normalizeDegrees` keeps
/// returning `[0, 360)` for everything that is *measured* or *logged*. Only the value handed to the renderer is
/// continuous.
public enum ShortestArc {
    /// Half a turn: the boundary where "shorter" has no answer and either direction is equally long.
    public static let halfTurnDegrees: Double = 180

    /// Wrap any angle into `(-180, +180]` — the signed shortest rotation it represents.
    ///
    /// The bounds matter and are pinned by a test: `+180` stays `+180` and `-180` becomes `+180`, so a
    /// half-turn crossing renders as one half-turn rather than as a full circle. A non-finite input has no
    /// direction at all and maps to `0` instead of poisoning the accumulated value with `NaN` (one `NaN`
    /// would freeze the needle for the rest of the session, since `NaN` never compares equal).
    public static func normalize180(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0 }
        var remainder = degrees.truncatingRemainder(dividingBy: 360)
        if remainder > halfTurnDegrees {
            remainder -= 360
        } else if remainder <= -halfTurnDegrees {
            remainder += 360
        }
        // `-0.0` is a distinct bit pattern that formats as "-0.0" and would make a vector diff look dirty for no
        // geometric reason: fold it into `+0.0`.
        return remainder == 0 ? 0 : remainder
    }

    /// The signed shortest rotation that takes `from` to `to`, in `(-180, +180]`.
    ///
    /// `delta(from: 359, to: 1) == +2` and `delta(from: 1, to: 359) == -2`. Both `from` and `to` may be
    /// continuous (outside `[0, 360)`): only the difference is wrapped.
    public static func delta(from: Double, to: Double) -> Double {
        guard from.isFinite, to.isFinite else { return 0 }
        return normalize180(to - from)
    }

    /// The next continuous angle after `previousContinuous`, aimed at `target`.
    ///
    /// This is the only function the views need. Feed its result to `.rotationEffect` and animate *that*:
    /// the value moves by the shortest arc each tick and is free to grow past 360 or shrink below 0, which is
    /// the whole point. A non-finite `target` returns `previousContinuous` unchanged, so a dropped compass
    /// sample holds the needle still instead of snapping it to north.
    public static func advance(_ previousContinuous: Double, toward target: Double) -> Double {
        guard previousContinuous.isFinite else { return target.isFinite ? target : 0 }
        guard target.isFinite else { return previousContinuous }
        let next = previousContinuous + delta(from: previousContinuous, to: target)
        return next.isFinite ? next : previousContinuous
    }

    /// `advance` with "no previous value yet": the first angle must JUMP into place, never animate in from zero.
    ///
    /// A needle that animates from `0°` to `213°` on the first frame of the Find screen is a spin the user did
    /// not cause, and it is the same class of bug as the wrap: the renderer being given a delta that was never
    /// measured.
    public static func advance(from previousContinuous: Double?, toward target: Double) -> Double {
        guard let previousContinuous else { return target.isFinite ? target : 0 }
        return advance(previousContinuous, toward: target)
    }

    /// How far the continuous value still is from `target`, in `(-180, +180]`. `0` means "exactly on target".
    ///
    /// Diagnostic only — it is what the tests assert to prove that repeated wraps do not accumulate error, and
    /// what a debug overlay could print. Production rendering never needs it.
    public static func residual(_ continuous: Double, target: Double) -> Double {
        delta(from: continuous, to: target)
    }
}
