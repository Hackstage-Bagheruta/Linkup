import Foundation

/// FIND-DIRECTION-UI-TRUTH (task `b38e79f6`): what the Find screen is allowed to claim about an arrow it did not
/// measure itself.
///
/// # The field report
///
/// iPhone 15 Pro / 15 Pro Max: `NINearbyObject.direction` is `nil` — `has_direction` 0 %, `uwb_caps
/// direction=false, precise_distance=true`. So the Find arrow on those phones does not come from Nearby Interaction
/// at all: it comes from our own range-rate solver (`RangeRateBearing` driven through `BearingLatch`, RADAR-2 /
/// UWB-DIRECTION-ALGO), which recovers an angle from the peer's range stream and the walker's own velocity, or — when
/// the friend has shared a pin — from GPS geometry to that pin (`DirectPinNav`).
///
/// Both of those are *derived* angles, and both can be right for the metres shown next to them. That is the report:
/// **distance good, direction sometimes plainly wrong**. This file is the UI half of the honesty budget: which
/// derived angle may be drawn, how old it is allowed to be, and what the screen says when it is not allowed.
///
/// # Why a separate, Foundation-only type
///
/// The rules below are the ones a field report is actually about, and every one of them is arithmetic over two
/// numbers. Keeping them here (and not inside `FindFriendView`) is what lets `tools/ios/
/// find_direction_ui_geometry_tests.sh` prove them on a Linux host with no Xcode: the *view* is `swiftc -parse`d,
/// the *truth rules* it calls are compiled and tested.
///
/// Nothing here is user copy that mentions a sigma. The sigma stays internal (`UWBBearingSigma` → `FindCompass
/// .maxWedgeDeg` → the wedge, plus the DEBUG line), per the human lead's 2026-12-14 ruling.
public enum FindArrowTruth {
    /// Where a drawn bearing came from. Not a wire value and not user copy: the DEBUG Find-path line prints it so a
    /// field report can say *which* arrow pointed the wrong way.
    public enum Origin: String, Equatable, Sendable, CaseIterable {
        /// `NINearbyObject.direction`, projected with the measured pitch. The OS measured the angle in this sample.
        case measured
        /// Our own velocity solver: `RangeRateBearing` → `BearingLatch.held` → `RadarUWBCoordinator.latchedOr`.
        /// A DERIVED angle: the peer is declared stationary and the walker is assumed to have moved through a turn.
        case solved
        /// A GPS bearing to the friend's static pin (`DirectPinNav`). A derived angle over two error bars.
        case pinned
    }

    /// How long a **solved** (held) bearing may still be drawn, seconds.
    ///
    /// This is deliberately the same number as `FindCompass.arrowExitSec`, and
    /// `FindDirectionUITruthTests.testSolvedHoldWindowIsTheCompassExitWindow` fails if the two ever drift apart:
    /// the compass's own rule is "no usable bearing for 5 s → *Look around*", and a derived angle is a bearing the
    /// solver obtained at an INSTANT. `BearingLatch` holds it through refusals on purpose (a bearing that flickers
    /// is a broken screen), and that is exactly why the screen needs an upper bound: the latch's invalidation rules
    /// bound *geometry* (`travelled`, `distance_jumped`, `bearing_changed`) and *measurement arrival* (`ttl_expired`
    /// = 3 s of no peer range), and none of them bounds "the solve is old but the walker stopped moving".
    ///
    /// A walker who turns, stops, and stands still while the peer stays put keeps every latch rule satisfied
    /// (ranges keep arriving, the range stops changing, no travel, and the solver keeps refusing with
    /// `peer_stationary` so there is no newer solve to disagree). Without this bound the arrow stays on screen,
    /// frozen, indefinitely — the one state the field report describes as "the arrow points the wrong way while the
    /// metres are right".
    public static let solvedHoldMaxAgeSec: Double = 5.0

    /// May a bearing of this age be drawn as an arrow?
    ///
    /// - `nil` / non-finite age is **usable**: an unknown age is not evidence of an old solve. This is the same
    ///   convention as `UWBFindDistance.isStale` (\"an unknown age is not evidence of an old sample\"), so the two
    ///   rules cannot disagree about the same number.
    /// - A finite age is usable while `age < maxAgeSeconds`. The boundary is exclusive for the same reason
    ///   `UWBFindDistance.isStale` uses `>=`: at exactly the window the measurement is not fresh any more.
    public static func bearingUsable(ageSeconds: Double?, maxAgeSeconds: Double = solvedHoldMaxAgeSec) -> Bool {
        guard let ageSeconds, ageSeconds.isFinite else { return true }
        guard maxAgeSeconds.isFinite, maxAgeSeconds > 0 else { return false }
        return ageSeconds < maxAgeSeconds
    }

    /// `4.2 s` — whole tenths, never negative, never `NaN`. `nil` for an unknown age so a caller can say nothing
    /// instead of printing a zero it did not measure.
    public static func ageText(_ ageSeconds: Double?) -> String? {
        guard let ageSeconds, ageSeconds.isFinite else { return nil }
        return String(format: "%.1f s", max(0, ageSeconds))
    }

    /// The `arrow` segment of `FindPathStatus.line` — `none`, or `held solved 4.2 s`.
    ///
    /// DEBUG only in the sense that the whole Find-path line is DEBUG (`FindPathStatus` is inside `#if DEBUG`), and
    /// the origin/age pair is deliberately NOT user copy: a user is owed "Direction unknown here", not
    /// "solved 4.2 s".
    public static func arrowText(held: Bool, origin: Origin?, ageSeconds: Double? = nil) -> String {
        guard held else { return "none" }
        guard let origin else { return "held" }
        guard let age = ageText(ageSeconds) else { return "held \(origin.rawValue)" }
        return "held \(origin.rawValue) \(age)"
    }
}
