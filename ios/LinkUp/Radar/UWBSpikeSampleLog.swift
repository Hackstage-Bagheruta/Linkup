#if DEBUG
import Foundation

/// IOS-UWB-SPIKE / SPIKE-COPY-RESULTS (task `b3f7d823`): the `uwb_sample` LOG-v1 event, and the rate limit that
/// keeps it from burying the rest of the log. Foundation-only, so the shape and the throttle are testable with no
/// radio and no Xcode (`tools/ios/uwb_spike_pure_tests.sh`).
///
/// # Why this exists
///
/// The three test iPhones wrote ~25k `linkup-events.jsonl` lines each and **zero** `uwb_sample` lines, so a
/// two-phone UWB run left no machine-readable trace: §4.1's numbers existed only on the screen and in whatever
/// a person transcribed. `radar_plot` covers the BLE/GPS plot (`docs/spec/LOC-FUSE.md` §8–§9); nothing covered
/// the radio that is supposed to answer §5.1. This is that event.
///
/// # Why it is additive and why that is safe
///
/// LOG-v1 addendum rules, same as `relay_stats` and `radar_plot`: Gate 2 tooling ignores an unknown `ev`
/// (`docs/spec/LOG-v1-relay-counters.md`, `tools/gate2_check.py` reads only the events it grades). Nothing
/// existing changes meaning, no record type is reused, and the event is `#if DEBUG` on both ends — the writer
/// here is only reachable from the spike, which does not exist in a release build.
///
/// # What it may never contain
///
/// No coordinates, no discovery token, no token fingerprint, no peer id (the spike's peer is deliberately
/// unidentified: the token is the only identifier and it never leaves the two phones — `UWB-FINDING` §3.3).
/// Three keys, and a test pins the set:
///
/// | `detail` key | Value |
/// |---|---|
/// | `distance_cm` | the raw distance the screen prints as `Distance (raw)`, in **centimetres**, so the figure stays integral without losing the `%.2f m` resolution the tape check needs. `-1` = the OS reported no finite distance (never `0`) |
/// | `has_direction` | `true` iff the OS delivered a horizontal bearing **for that sample** (`relativeAzimuthDegrees != nil`). This is *not* `mode == .arrow`: the arrow additionally needs the 5 s hold and the gate (`UWB-FINDING` REQ-C), and conflating the two would make the log claim arrows the screen refused |
/// | `age_ms` | milliseconds between the sample being observed and the record being written. At the current call site the record is written on arrival, so it is ~0; the key exists so a future throttled/timer-driven writer cannot label a stale distance as fresh |
public enum UWBSpikeSampleEvent {
    /// The `ev` string. `LogEventName.uwbSample` must stay identical to this; a test asserts both.
    public static let name = "uwb_sample"

    public static let distanceKey = "distance_cm"
    public static let hasDirectionKey = "has_direction"
    public static let ageKey = "age_ms"

    /// Exactly the keys a record may carry, in the order they are documented above.
    public static let detailKeys = [distanceKey, hasDirectionKey, ageKey]

    /// The sentinel for "the OS gave us no finite distance": an explicit `-1` beats a missing key, because a
    /// missing key cannot be told apart from an old build and a `0` cannot be told apart from a real zero.
    public static let noFiniteDistance = -1

    /// At most one record per second per session (`SPIKE-COPY-RESULTS` §4: a 10-minute run must not add 25k lines).
    public static let minIntervalSeconds: Double = 1

    /// `%.2f m` → integer centimetres. Anything the screen would refuse to print becomes `noFiniteDistance`.
    public static func distanceCentimetres(_ meters: Float?) -> Int {
        guard let meters, meters.isFinite, meters >= 0 else { return noFiniteDistance }
        let centimetres = (Double(meters) * 100).rounded()
        guard centimetres.isFinite, centimetres >= 0, centimetres < 10_000_000 else { return noFiniteDistance }
        return Int(centimetres)
    }
}

/// When to write a `uwb_sample`: first sample always, then at most once per second, plus immediately whenever
/// `hasDirection` flips (the flip is the transition the field check is looking for — "the arrow appears / the
/// direction goes away" — and throttling it away would delete the finding).
///
/// A value type with a `mutating` `admit`, so the session's `record(sample:)` can stay a one-liner and a test can
/// drive a whole 5-second stream through it without a session, a radio or a clock.
public struct UWBSpikeSampleRateLimit: Equatable, Sendable {
    public let minIntervalSeconds: Double
    /// How many records this limiter has admitted. Diagnostics only; the session does not read it back.
    public private(set) var emittedCount: Int = 0
    private var lastEmittedAt: TimeInterval?
    private var lastHasDirection: Bool?

    public init(minIntervalSeconds: Double = UWBSpikeSampleEvent.minIntervalSeconds) {
        self.minIntervalSeconds = max(0, minIntervalSeconds)
    }

    /// `true` when this sample should become a record.
    ///
    /// - Parameters:
    ///   - sampledAt: monotonic seconds (`ProcessInfo.systemUptime`, the clock the whole spike uses).
    ///   - hasDirection: whether the OS measured a bearing for this sample.
    ///
    /// A clock that steps backwards suppresses rows until it catches up rather than emitting a burst: NI samples
    /// are stamped with `systemUptime`, which is monotonic, so this is a guard and not a case in the field.
    public mutating func admit(sampledAt: TimeInterval, hasDirection: Bool) -> Bool {
        let flipped = lastHasDirection.map { $0 != hasDirection } ?? false
        let first = lastEmittedAt == nil
        if !first, !flipped, let lastEmittedAt {
            let elapsed = sampledAt - lastEmittedAt
            if elapsed < minIntervalSeconds { return false }
        }
        emittedCount += 1
        lastEmittedAt = sampledAt
        lastHasDirection = hasDirection
        return true
    }

    /// Forget the previous run: the next sample is "the first sample of this session" and is written at once.
    public mutating func reset() {
        emittedCount = 0
        lastEmittedAt = nil
        lastHasDirection = nil
    }
}
#endif
