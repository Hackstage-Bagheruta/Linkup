import Foundation

/// FIND-DISTANCE-TRUTH (task `727cf0a4`): the measured UWB distance as **user copy**, and the order Find must
/// consult its distance sources in. Foundation-only and dependency-free, so `tools/ios/uwb_spike_pure_tests.sh`
/// runs it — which is what makes the parity claim in the task a test instead of a reading.
///
/// # Why this exists
///
/// The human lead's ruling: the DEBUG UWB spike's distance meter is the distance truth. The spike *shows* that
/// number (`Distance (raw)` on the instrument row, and `UWBSpikeFinding.label` as the product-shaped row). Find
/// showed only a band — "right here" / "nearby" / "same area" — computed from `distance ± halo`, so a perfectly good
/// 2.34 m range was printed as a word, and a GPS halo could push it to "distance uncertain" while the radio knew
/// better.
///
/// So Find now shows the measured number too, and **this file is the single wording rule for it**:
///
/// - metres, **one decimal**, never two — `~2.3 m` for `2.34 m` (`UWB-FINDING` §6.6 rule 1 / FIND-COMPASS F3: the
///   product is not entitled to a two-decimal metre figure; that belongs to the debug instrument row);
/// - `Close by` under a metre, the same rule and the same word as `UWBSpikeFinding.closestLabel`;
/// - **no sigma, no wedge, no degrees** (human lead, 2026-12-14: users do not care). The sigma stays where it is
///   useful — the internal `FindCompass` wedge gate and the DEBUG Find line;
/// - an age suffix instead of a blank when the last NI sample is old (`PrecisionRanging` used to nil the whole
///   measurement after 2 s, so a momentary gap erased the distance and the arrow; the spike keeps the last sample
///   on screen and now Find does too).
///
/// The band wording (`FindCompass.distanceText`) is deliberately untouched: it is the frozen FIND-COMPASS copy
/// replayed against `core/radar/traces/compass_vectors.json`, and this file adds a number *next to* it rather than
/// changing it. No spec vector changes.
public enum UWBFindDistance {
    /// The one-decimal product copy never prints a number under a metre: a UWB range that short says nothing worth
    /// reading. Same threshold, same words as `UWBSpikeFinding.closestLabel`.
    public static let closestCopy = "Close by"
    public static let closestMeters: Double = 1

    /// `PrecisionRanging`'s default staleness window, in seconds. One constant, referenced by the session
    /// (`UWBFindFeed.plot` + `PrecisionRanging.init`) so the number the copy calls "old" and the number the ranging
    /// layer calls "not fresh" cannot drift apart.
    public static let staleAfterSeconds: Double = 2

    /// User-visible copy for a measured distance: `~2.3 m`, or `Close by`, or `nil` when there is no number at all.
    ///
    /// Two decimals are never printed, and a non-finite or negative distance is not a distance.
    public static func copy(_ meters: Double?) -> String? {
        guard let meters, meters.isFinite, meters >= 0 else { return nil }
        if meters < closestMeters { return closestCopy }
        return "~" + String(format: "%.1f", meters) + " m"
    }

    /// FIND-UWB-DISTANCE (human lead 2026-12-13): the Find screen's MAIN distance when a UWB range exists — the raw
    /// Nearby Interaction distance the spike showed, taken as the source of truth. Whole metres from 1 m up
    /// (`3 m`), two decimals under a metre (`0.85 m`), and the age suffix when the last sample is stale.
    /// Review (glm, d04c030): a "range" past this is garbage, not a distance (UWB ranges tens of metres); it is
    /// refused like NaN, which also keeps `Int(_:)` from trapping on a huge finite Float.
    public static let displayMaxMeters: Double = 1_000

    public static func display(_ meters: Double?, ageSeconds: Double? = nil,
                               staleAfter: Double = staleAfterSeconds) -> String? {
        guard let meters, meters.isFinite, meters >= 0, meters <= displayMaxMeters else { return nil }
        // Decide on the ROUNDED centimetres, so 0.996 m is "1 m" (the whole-metre rule), never "1.00 m".
        let centimetres = (meters * 100).rounded()
        let text = centimetres < 100
            ? String(format: "%.2f m", centimetres / 100)
            : "\(Int(meters.rounded())) m"
        guard isStale(ageSeconds: ageSeconds, staleAfter: staleAfter), let age = ageSeconds, age.isFinite else {
            return text
        }
        return text + " · " + ageSuffix(age)
    }

    /// The same copy, plus how old the measurement is when it is older than `staleAfter` — `~2.3 m · 6 s old`.
    ///
    /// A gap is visible instead of blank: the number and its age are both true, and neither pretends to be live.
    public static func copy(_ meters: Double?, ageSeconds: Double?, staleAfter: Double = staleAfterSeconds) -> String? {
        guard let text = copy(meters) else { return nil }
        guard isStale(ageSeconds: ageSeconds, staleAfter: staleAfter), let age = ageSeconds, age.isFinite else {
            return text
        }
        return text + " · " + ageSuffix(age)
    }

    /// Whether a measurement of this age is past the freshness window.
    ///
    /// The boundary is `age >= staleAfter`, which is exactly the rule `PrecisionRanging.estimate(for:)` has always
    /// applied (`age < freshness` = fresh). Keeping the same boundary is the point: the copy's "old" and the ranging
    /// layer's "not fresh" must be one rule, or Find would print an age suffix for a sample the radar still trusts.
    /// `nil`/non-finite age is never stale: an unknown age is not evidence of an old sample.
    public static func isStale(ageSeconds: Double?, staleAfter: Double = staleAfterSeconds) -> Bool {
        guard let ageSeconds, ageSeconds.isFinite, staleAfter.isFinite else { return false }
        return ageSeconds >= staleAfter
    }

    /// `6 s old` — whole seconds, floored, never negative.
    public static func ageSuffix(_ ageSeconds: Double) -> String {
        let whole = ageSeconds.isFinite ? max(0, Int(ageSeconds.rounded(.down))) : 0
        return "\(whole) s old"
    }

    /// REQ-1..3 hold rule, in one place: a lost bearing may be held across a gap only for a real point whose compass
    /// is usable and whose distance did **not** come from Bluetooth RSSI.
    ///
    /// `FindCompass.step` calls this for its `canHold` decision. It exists as a named function because of the bug
    /// this task fixes: `UWBFindFeed.plot` used to mark a *measured* UWB row `rssiOverride: true`, which made a real
    /// UWB fix look like an RSSI estimate and silently cost it the hold.
    public static func canHoldArrow(isPoint: Bool, headingUsable: Bool, distanceCameFromRSSI: Bool) -> Bool {
        isPoint && headingUsable && !distanceCameFromRSSI
    }
}

/// Where a Find distance came from. The flag `FindCompass` reads (`rssiOverride`) means exactly one thing — *this
/// distance was derived from Bluetooth RSSI* — so the values are named after the provenance instead of a boolean
/// literal at the call site.
public enum DistanceProvenance: String, Equatable, Sendable, CaseIterable {
    /// Nearby Interaction measured it. A real observation, never an RSSI estimate.
    case uwb
    /// GPS geometry (own fix to the friend's fix).
    case gps
    /// Bluetooth RSSI turned into a distance (an upper bound, never a measurement).
    case rssi

    /// The value `FindCompass.PlotInput.rssiOverride` must carry for this provenance.
    public var rssiOverride: Bool { self == .rssi }

    /// True only for an RSSI-derived distance: it feeds the F1 contradiction hysteresis and it vetoes the arrow
    /// hold, both of which are about a distance that is a bound rather than a measurement.
    public var isRSSIDerived: Bool { self == .rssi }
}

/// Which of the three distance sources Find shows for one friend.
public enum UWBFindSource: String, Equatable, Sendable, CaseIterable {
    case uwb
    case gps
    case rssi

    /// The order the human lead ruled and the radar already implements (`RadarDirectionPrecedence`):
    /// **UWB > GPS > RSSI**. `nil` = nothing to show for this friend.
    ///
    /// `AppState.findCompassPlot` asks this instead of hard-coding the `if let uwb { … }` chain, so "a live UWB fix
    /// beats a GPS/RSSI plot for the same friend" is a tested statement rather than a reading.
    public static func preferred(uwb: Bool, gps: Bool, rssi: Bool) -> UWBFindSource? {
        if uwb { return .uwb }
        if gps { return .gps }
        if rssi { return .rssi }
        return nil
    }
}
