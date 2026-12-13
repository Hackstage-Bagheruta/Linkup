#!/usr/bin/env bash
# FIND-COMPASS-TAB-STARTFIND (bus 10124, task b38e79f6): the Find surfaces' ranging-start rule, with no Xcode.
#
# The field trace (09:03-09:06 on deab131): the opener's token retry worked (request -> timedOut -> a new request
# every ~9 s, 20+ attempts) but there was NO ranging, and the responder had 0 `find_gate` records while still writing
# `prompt_state_changed` - i.e. its Find session was OPEN (that event cannot be written without `findFriendId != nil`,
# AppState.logFindTurn) with no NI session behind it, and nothing ever asked for one again:
#   * `AppState.startFind` is the only caller of `RadarUWBCoordinator.startFind` and runs once per session;
#   * a dead session (`PrecisionRangingEvent.lost` -> `stop()`) leaves the state at `.bluetooth` with no retry;
#   * the 1 s tick never touched the ranging start, and the Compass dial's tap only revealed the Find screen.
#
# What this lane proves on a Linux host:
#   * the DECISION (`FindRangingKeepalive.shouldAttempt`) per surface: tick / Compass dial / Find screen may ask, at
#     most once per 5 s, only while the session has no NI session; a live or negotiating session never asks; a peer
#     denial never asks; a closed Find or an unpaired friend never asks;
#   * the CALL: the REAL `RadarUWBCoordinator` + the REAL `PrecisionRanging`, driven by a mock NI adapter and a mock
#     exchange, so the assertion "the start path is invoked / not invoked per surface" runs against the object a
#     phone runs - and the `find_gate` diagnostic is counted from the same sink `AppState` wires to the log.
#
# NOT provable here: SwiftUI/UIKit/CoreMotion/NearbyInteraction do not exist on Linux, so `FindFriendView`,
# `CompassDialView`, `RadarView` and `AppState` are `swiftc -parse`d only, and the CoreMotion-facing types the
# coordinator names (`RangeRateBearingTracker`, `PedometerVelocitySource`, `RangeRateBearingPolicy`) plus the
# adapter (`NearbyInteractionPeerRanging`) are harness stubs, transcribed below - the same pattern as
# `tools/ios/uwb_spike_pure_tests.sh`'s HarnessStubs.
#
# Usage:  tools/ios/compass_tab_startfind_tests.sh
# Needs:  a `swift` executable (Swift 5.9+) + `swiftc`.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=${TMPDIR:-/tmp}/compass-tab-startfind-$$
trap 'rm -rf "$work"' EXIT

if ! command -v swift >/dev/null 2>&1; then
    echo "FAIL no swift on PATH (see the header of tools/ios/uwb_spike_pure_tests.sh)" >&2
    exit 2
fi

mkdir -p "$work/Sources/LinkUp" "$work/Tests/LinkUpTests"

# Byte-identical copies of product sources. Nothing here is edited to make it compile.
product_sources=(
    # The ranging gate itself: the consent + flag + hardware conditions, the token exchange, the `find_gate` record.
    "ios/LinkUp/Radar/PrecisionRanging.swift"
    # The coordinator seam under test: startFind / ensureFindRanging / stopFind.
    "ios/LinkUp/Radar/RadarUWBCoordinator.swift"
    # The pure rule the app layer applies before every attempt.
    "ios/LinkUp/Signal/FindRangingKeepalive.swift"
    # Dependencies of the two above that are themselves Foundation-only.
    "ios/LinkUp/Radar/UWBFindBearing.swift"
    "ios/LinkUp/Signal/FindCompass.swift"
    "ios/LinkUp/Signal/FindArrowTruth.swift"
    "ios/LinkUp/Signal/UWBFindDistance.swift"
    "ios/LinkUp/Signal/BearingLatch.swift"
    "ios/LinkUp/Signal/RangeRateBearing.swift"
    "ios/LinkUp/Signal/FindBearingEvent.swift"
)
for source in "${product_sources[@]}"; do
    cp "$repo_root/$source" "$work/Sources/LinkUp/"
done

test_sources=(
    "ios/LinkUpTests/FindRangingKeepaliveTests.swift"
    "ios/LinkUpTests/RadarUWBCoordinatorFindSurfaceTests.swift"
)
for source in "${test_sources[@]}"; do
    cp "$repo_root/$source" "$work/Tests/LinkUpTests/"
done

# STUBS - the only file here that is not copied from the repo. It transcribes exactly the types
# `RadarUWBCoordinator.swift` names but cannot compile on Linux:
#   * `RadarDirectionMath` / `RadarDirectionSource` / `RadarFriendPlot` / `ReliableDirectionSourceKind` and `Radar6`
#     - from `ios/LinkUp/Signal/RadarDirection.swift` (imports CoreGraphics) and `Radar6.swift` (pulls LOC-FUSE).
#     The same transcription `tools/ios/uwb_spike_pure_tests.sh` compiles `FindCompass` with, so the two lanes cannot
#     disagree about `normalizeDegrees`; `evaluate` is the honest minimum the coordinator's precedence rule needs.
#   * `RangeRateBearingTracker` / `RangeRateBearingTracker.Outcome` / `RangeRateBearingPolicy` and
#     `PedometerVelocitySource` - from `ios/LinkUp/Radar/RangeRateBearingTracker.swift`, which imports CoreMotion.
#     Only the members the coordinator names are transcribed, all no-ops: with `rangeRateEnabled: false` (what the
#     tests construct) they are never even called.
#   * `NearbyInteractionPeerRanging` - from `ios/LinkUp/Radar/NearbyInteractionPeerRanging.swift`, which imports
#     NearbyInteraction. Only the production convenience constructor names it; the tests use the designated one.
cat > "$work/Sources/LinkUp/HarnessStubs.swift" <<'STUBS'
// Harness-only transcriptions — NOT product source, and not copied from the repo.
import Foundation

// MARK: EventLogger.swift — the ONE type `FindBearingEvent` borrows (`LogDetailValue`, EventLogger.swift:105),
// transcribed verbatim. The logger itself pulls the spike sample log in, which this lane has no reason to compile.

public enum LogDetailValue: Encodable, Equatable, Sendable {
    case string(String)
    case int(Int)
    case bool(Bool)
    case stringArray([String])

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value):
            try container.encode(value)
        case let .int(value):
            try container.encode(value)
        case let .bool(value):
            try container.encode(value)
        case let .stringArray(value):
            try container.encode(value)
        }
    }
}

// MARK: RadarDirection.swift (CoreGraphics) — only the members the coordinator and FindCompass read.

public enum ReliableDirectionSourceKind: Equatable, Sendable {
    case uwb
    case gps
}

public enum RadarDirectionSource: Equatable, Sendable {
    case uwb(bearingDegrees: Double, distanceMeters: Double)
    case gps(selfLat: Double, selfLon: Double, selfAccuracyMeters: Double,
             peerLat: Double, peerLon: Double, peerAccuracyMeters: Double)
    case rssiOnly(distanceMeters: Double)
}

public enum RadarFriendPlot: Equatable, Sendable {
    case reliableBearing(absoluteBearingDegrees: Double, relativeBearingDegrees: Double,
                         distanceMeters: Double, source: ReliableDirectionSourceKind)
    case distanceRingOnly(distanceMeters: Double)
}

public enum RadarDirectionMath {
    /// Transcribed verbatim from `ios/LinkUp/Signal/RadarDirection.swift:130`.
    public static func normalizeDegrees(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0.0 }
        let rem = degrees.truncatingRemainder(dividingBy: 360.0)
        let positive = rem < 0 ? rem + 360.0 : rem
        if positive >= 360.0 || positive == 0.0 {
            return 0.0
        }
        return positive
    }

    /// The honest minimum of `RadarDirectionMath.evaluate` (`RadarDirection.swift:256`): a finite UWB bearing is a
    /// reliable bearing, everything else is a distance ring. No test in this lane drives the GPS branch.
    public static func evaluate(source: RadarDirectionSource, deviceHeadingDegrees: Double) -> RadarFriendPlot {
        switch source {
        case let .uwb(bearingDegrees, distanceMeters):
            guard bearingDegrees.isFinite, distanceMeters.isFinite, distanceMeters >= 0 else {
                return .distanceRingOnly(distanceMeters: distanceMeters.isFinite ? max(0, distanceMeters) : 0)
            }
            let absolute = normalizeDegrees(bearingDegrees)
            return .reliableBearing(absoluteBearingDegrees: absolute,
                                    relativeBearingDegrees: normalizeDegrees(bearingDegrees - deviceHeadingDegrees),
                                    distanceMeters: distanceMeters, source: .uwb)
        case let .gps(_, _, _, _, _, peerAccuracyMeters):
            return .distanceRingOnly(distanceMeters: max(0, peerAccuracyMeters))
        case let .rssiOnly(distanceMeters):
            return .distanceRingOnly(distanceMeters: max(0, distanceMeters))
        }
    }
}

// MARK: Radar6.swift (LOC-FUSE / RADAR-3) — only the members `FindCompass` reads. Same transcription as the
// uwb_spike_pure_tests.sh harness.

public enum Radar6 {
    public static let compassMaxAccuracyDeg: Double = 45

    public struct Plot: Equatable, Sendable {
        public var bearingDeg: Double
        public var distanceM: Double
        public var haloM: Double
        public var label: String
        public var rssiOverride: Bool = false
        public var gpsDistanceM: Double? = nil
        public var bearingKnown: Bool = true

        public init(bearingDeg: Double, distanceM: Double, haloM: Double, label: String,
                    rssiOverride: Bool = false, gpsDistanceM: Double? = nil, bearingKnown: Bool = true) {
            self.bearingDeg = bearingDeg
            self.distanceM = distanceM
            self.haloM = haloM
            self.label = label
            self.rssiOverride = rssiOverride
            self.gpsDistanceM = gpsDistanceM
            self.bearingKnown = bearingKnown
        }
    }

    public static func listLabel(rssiDistanceM: Double?) -> String {
        guard let d = rssiDistanceM, d.isFinite else { return "close by" }
        return "~\(Int(max(0, d).rounded())) m"
    }
}

// MARK: RangeRateBearingTracker.swift (CoreMotion) — the members `RadarUWBCoordinator` names, all no-ops.

enum RangeRateBearingPolicy {
    static let enabledDefaultsKey = "linkup.uwbRangeRateBearing.v1"
    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledDefaultsKey)
    }
}

final class RangeRateBearingTracker {
    /// Transcribed from `ios/LinkUp/Radar/RangeRateBearingTracker.swift:46` (the real file imports CoreMotion).
    struct Outcome: Equatable {
        let bearingDeg: Double?
        let sigmaDeg: Double?
        let reason: String
        let nPairs: Int
        let takenAt: TimeInterval
        var candidates: RangeRateBearing.Candidates? = nil
        var rangeRateMps: Double? = nil
        var windowTurnDeg: Double? = nil
        var windowTravelM: Double? = nil

        var isUsable: Bool { bearingDeg != nil && sigmaDeg != nil }
    }

    /// Transcribed from `RangeRateBearingTracker.swift:70`.
    static let freshness: TimeInterval = 2

    private(set) var outcome: Outcome?

    init() {}

    func note(rangeMeters: Double, velocity: (x: Double, y: Double)?,
              peerVelocity: [RangeRateBearing.VelocitySample]? = nil, ageSeconds: Double = 0,
              at now: TimeInterval? = nil) {}

    func reset() { outcome = nil }

    func bearing(now: TimeInterval? = nil) -> (bearingDeg: Double, sigmaDeg: Double)? { nil }

    func debugInject(bearingDeg: Double?, sigmaDeg: Double?, reason: String = "", at now: TimeInterval? = nil) {}
}

final class PedometerVelocitySource {
    var speedMps: Double { 0 }
    func start() {}
    func stop() {}
}

// MARK: NearbyInteractionPeerRanging.swift (NearbyInteraction) — only the production convenience constructor names it.

// MARK: IdentityCodec.swift — the one extension the coordinator uses (`friendID.hexString`).

public extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

// MARK: NearbyInteractionPeerRanging.swift (NearbyInteraction)

@MainActor
final class NearbyInteractionPeerRanging: NativePeerRanging {
    var isAvailable: Bool { false }
    func prepare(events: @escaping (PrecisionRangingEvent) -> Void) throws -> Data { Data() }
    func run(peerToken: Data) throws {}
    func stop() {}
}
STUBS

cat > "$work/Package.swift" <<'MANIFEST'
// swift-tools-version:5.9
import PackageDescription

// The module is named LinkUp on purpose: the test files say `@testable import LinkUp`, exactly as they do in
// ios/LinkUpTests, so no test source is edited to run here. Debug configuration, so `#if DEBUG` code (the
// `find_gate` sink, `FindBearingEvent`) compiles exactly as it does on a phone running a debug build.
let package = Package(
    name: "LinkUp",
    targets: [
        .target(name: "LinkUp", path: "Sources/LinkUp"),
        .testTarget(name: "LinkUpTests", dependencies: ["LinkUp"], path: "Tests/LinkUpTests"),
    ]
)
MANIFEST

echo "harness: $work"
echo "product sources are byte-identical copies; verify with:"
for source in "${product_sources[@]}"; do
    echo "  sha256sum \"$repo_root/$source\" \"$work/Sources/LinkUp/$(basename "$source")\""
done
echo "not copied (harness-only stubs): Sources/LinkUp/HarnessStubs.swift"

cd "$work"
COMPASS_TAIL=${COMPASS_TAIL:-40}
swift test 2>&1 | tail -n "$COMPASS_TAIL"

# ---------------------------------------------------------------------------------------------------------------
# Parse-check the half Linux cannot compile: the surfaces that call the seam, and the app layer that rate-bounds it.
# ---------------------------------------------------------------------------------------------------------------
echo
echo "== swiftc -parse: the files this change touches that Linux cannot compile =="
for source in \
    "ios/LinkUp/Views/FindFriendView.swift" \
    "ios/LinkUp/Views/CompassDialView.swift" \
    "ios/LinkUp/Views/RadarView.swift" \
    "ios/LinkUp/AppState.swift"
do
    if swiftc -parse "$repo_root/$source" 2>"$work/parse.err"; then
        echo "  parse OK   $source"
    else
        echo "  PARSE FAIL $source"
        cat "$work/parse.err"
        exit 1
    fi
done
