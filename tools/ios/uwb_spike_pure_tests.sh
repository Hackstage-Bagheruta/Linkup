#!/usr/bin/env bash
# IOS-UWB-SPIKE (task 89220f17) + SPIKE-COPY-RESULTS (task b3f7d823): run the spike's pure XCTest files without
# Xcode.
#
# The token codec (`ios/LinkUp/Radar/UWBSpikeTokenCodec.swift`), the capability gate and the honesty declaration
# (`ios/LinkUp/Radar/UWBSpikeFinding.swift`), the one-tap field sheet (`UWBSpikeResultsSheet.swift`) and the
# `uwb_sample` event shape + rate limit (`UWBSpikeSampleLog.swift`) import Foundation and nothing else, so they
# compile outside the app. So does `ios/LinkUp/Logging/EventLogger.swift` — the LOG-v1 record types and the typed
# helpers — provided the three types it borrows from files Linux cannot import are stubbed (see STUBS below),
# which is why the real `LogEventName.uwbSample` and a real JSONL line can be asserted here instead of in a
# Mac-only test run.
#
# It is NOT a substitute for `xcodebuild build-for-testing` or a device build: it cannot see SwiftUI, UIKit or
# NearbyInteraction at all. `UWBSpikeSession.swift` and `UWBDebugSpikeView.swift` — the two files the event and the
# sheet are wired into — are NOT compiled here; they are only `swiftc -parse`d (docs/ops/IOS-UWB-SPIKE.md §5).
#
# Packages must be built in **debug** configuration: the new sources are inside `#if DEBUG`, and `swift test`
# defaults to debug, which defines it. `swift test -c release` would silently compile none of them.
#
# FIND-DISTANCE-TRUTH (task 727cf0a4): `Signal/UWBFindDistance.swift` joins the sandbox, and the parity claim of that
# task is asserted here against the REAL `FindCompass`/`UWBFindFeed` — one distance value renders the same
# user-visible string through the spike's copy (`UWBSpikeFinding.label`) and Find's (`UWBFindDistance.copy`), a
# measured UWB row is not an RSSI row (`rssiOverride`), a stale sample keeps its number and gains an age, and Find
# prefers a live UWB fix over a GPS/RSSI plot.
#
# UWB-FIND-TOKEN (task 9f2d80e4) extends the same sandbox with the `RANGE` (0x08) token carrier
# (`ios/LinkUp/Radar/UWBRangeTokenFrame.swift`), the exchange that answers it (`UWBRangeTokenExchange.swift`), the
# honest `±σ` bearing model used by Find (`UWBFindBearing.swift`), the real `PrecisionRanging` and the real
# `FindCompass` — so the wedge rule (`≤ 25°`) is exercised on the product code, not on a copy of it.
# Two more harness-only stubs are transcribed for that: `RadarDirectionMath.normalizeDegrees` and the members of
# `Radar6` that `FindCompass` reads (see FIND_STUBS below).
#
# Usage:  tools/ios/uwb_spike_pure_tests.sh
# Needs:  a `swift` executable (Swift 5.9+). On Fedora: dnf download swift-lang swift-lang-runtime,
#         extract with rpm2cpio, then export PATH/LD_LIBRARY_PATH/LIBRARY_PATH to it.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=${TMPDIR:-/tmp}/uwb-spike-pure-$$
trap 'rm -rf "$work"' EXIT

if ! command -v swift >/dev/null 2>&1; then
    echo "FAIL no swift on PATH: install a Swift toolchain, or run this in an Xcode environment" >&2
    exit 2
fi

mkdir -p "$work/Sources/LinkUp" "$work/Tests/LinkUpTests"

# Byte-identical copies of product sources. Nothing in this list is edited to make it compile.
#
# UWB-FIND-TOKEN (task 9f2d80e4) added the RANGE carrier and the exchange that lets `RadarUWBCoordinator` stop
# being constructed with `exchange: nil`. Both are inside `#if DEBUG` and need `swift test` (debug) exactly like the
# spike files above; `swift test -c release` would compile neither them nor their tests.
product_sources=(
    "ios/LinkUp/Radar/UWBSpikeTokenCodec.swift"
    "ios/LinkUp/Radar/UWBSpikeFinding.swift"
    "ios/LinkUp/Radar/UWBSpikeResultsSheet.swift"
    "ios/LinkUp/Radar/UWBSpikeSampleLog.swift"
    "ios/LinkUp/Radar/UWBRangeTokenFrame.swift"
    "ios/LinkUp/Radar/UWBRangeTokenExchange.swift"
    "ios/LinkUp/Radar/UWBFindBearing.swift"
    "ios/LinkUp/Radar/PrecisionRanging.swift"
    "ios/LinkUp/Signal/FindCompass.swift"
    # FIND-DIRECTION-UI-TRUTH (task b38e79f6): the arrow-truth rules (which derived angle may be drawn, and for how
    # long). `UWBFindBearing.swift` reads `FindArrowTruth.solvedHoldMaxAgeSec`, so the two are compiled together here.
    "ios/LinkUp/Signal/FindArrowTruth.swift"
    # FIND-DISTANCE-TRUTH (task 727cf0a4): the measured-distance user copy, the rssiOverride/provenance rule and
    # the UWB > GPS > RSSI order Find consults. Foundation only, no dependencies.
    "ios/LinkUp/Signal/UWBFindDistance.swift"
    "ios/LinkUp/Logging/EventLogger.swift"
    # UWB-GUIDED-TURN: the observed turn + guided copy (defect 2/3), the bearing latch (defect 1), the DEBUG Find-path
    # line, and the PDR travel accumulator the first two are measured on. Foundation only — `OwnVelocitySource.swift`
    # (the CMMotionManager adapter) is NOT here: it imports CoreMotion, so it is only `swiftc -parse`d.
    "ios/LinkUp/Signal/TurnGuidance.swift"
    "ios/LinkUp/Signal/BearingLatch.swift"
    "ios/LinkUp/Signal/FindPathStatus.swift"
    "ios/LinkUp/Signal/OwnVelocityEstimator.swift"
    # DIRFRAME + DIRFIELD (task b38e79f6): the bearing solver the Find arrow actually comes from on a
    # phone with no native nearby-interaction direction (`direction = nil` on iPhone 15 Pro / 15 Pro Max),
    # plus the `find_bearing` record shape so the mirror-candidate pair the new event logs is asserted
    # against the REAL search - which the FIND-DIRECTION-ANALYSIS mechanism tests also drive.
    # Foundation-only: `RangeRateBearingTracker` (the CoreMotion half) is NOT here, only `swiftc -parse`d.
    "ios/LinkUp/Signal/RangeRateBearing.swift"
    "ios/LinkUp/Signal/FindBearingEvent.swift"
)
for source in "${product_sources[@]}"; do
    cp "$repo_root/$source" "$work/Sources/LinkUp/"
done

test_sources=(
    "ios/LinkUpTests/UWBSpikeCodecTests.swift"
    "ios/LinkUpTests/UWBSpikeGateTests.swift"
    "ios/LinkUpTests/UWBSpikeResultsTests.swift"
    "ios/LinkUpTests/UWBSpikeSampleLogTests.swift"
    "ios/LinkUpTests/UWBFindTokenTests.swift"
    # The existing RADAR-2 suite for `PrecisionRanging`: it guards the two DEBUG-only additions to that file
    # (`onLocalToken`, `PrecisionObservation.bearingSigmaDeg`) and needs nothing Linux cannot compile.
    "ios/LinkUpTests/PrecisionRangingTests.swift"
    # UWB-GUIDED-TURN: state machine transitions, the under-turn advisory at the measured 60° cliff, latch
    # persistence + one test per invalidation rule, the exact copy strings, the four instrumentation events, and the
    # DEBUG Find-path line.
    "ios/LinkUpTests/TurnGuidanceTests.swift"
    "ios/LinkUpTests/BearingLatchTests.swift"
    # UWB-DIRECTION-ACCURACY (194edba9) borrowed the latch's travel budget for a red proof and left the suite
    # Mac-only, so on this host the 25 deg hold contract had no guard at all. It is Foundation + XCTest only:
    # `BearingLatch` is the whole dependency.
    "ios/LinkUpTests/BearingLatchStalenessTests.swift"
    "ios/LinkUpTests/GuidedTurnLogTests.swift"
    "ios/LinkUpTests/FindPathStatusTests.swift"
    # OWN-VELOCITY's own suite, extended with the PDR travel accumulator the guidance reads.
    "ios/LinkUpTests/OwnVelocityEstimatorTests.swift"
    # DIRFRAME: the synthetic bearing table (peer at a known bearing, walker at a known velocity) and the
    # straight-walk geometries the solver must refuse instead of answering with the mirror.
    "ios/LinkUpTests/FindBearingFrameTests.swift"
    # UWB-MEASURED-PITCH (31bc4253): the measured attitude, the pitch it recovers, the sigma it collapses, the safe
    # degradation when Motion & Fitness is denied or gravity is NaN, and the red proof that the old 45° constant was
    # 30°+ wrong for a phone held flat at 2 m.
    "ios/LinkUpTests/RadarUWBPitchTests.swift"
    # FIND-DISTANCE-TRUTH: the spike↔Find distance parity (one string for 2.34 m), the visible age of a stale
    # sample, the rssiOverride/`canHoldArrow` provenance rule and the UWB > GPS > RSSI order.
    "ios/LinkUpTests/UWBFindDistanceParityTests.swift"
    # UWB-FIND-GATE-DIAG (task e97f4f81): one test per Find start refusal, the two post-gate families, the
    # `find_gate` record, and the gate/caps segments of the DEBUG Find-path line. `PrecisionRanging` and
    # `FindPathStatus` are already copied above; this suite needs nothing Linux cannot compile.
    "ios/LinkUpTests/UWBFindGateTests.swift"
    # FIND-DIRECTION-TELEMETRY (task b38e79f6): the `find_bearing` key set and sentinels, the two-candidate pair
    # against the real solver, and the release-path guard that every symbol of this event sits inside `#if DEBUG`.
    "ios/LinkUpTests/FindBearingEventTests.swift"
    # FIND-DIRECTION-ANALYSIS: the mechanism tests behind the "arrow wrong, metres right" field report.
    # Each one drives the real solver or the real latch through one deterministic geometry and pins the
    # behaviour the analysis measured; see the file header for what a fix flips.
    "ios/LinkUpTests/FindDirectionAnalysisTests.swift"
)
for source in "${test_sources[@]}"; do
    cp "$repo_root/$source" "$work/Tests/LinkUpTests/"
done

# STUBS — the only file here that is not copied from the repo. It transcribes exactly the three types
# `EventLogger.swift` borrows from files Linux cannot compile:
#   * `FrameType` / `LinkUpFrame` — from `ios/LinkUp/Protocol/FrameCodec.swift`, which needs `BLEConstants`, which
#     imports CoreBluetooth. Only the members `EventLogger` actually reads are transcribed.
#   * `LinkUpBLEManager.PairingDeliveryContext` — a parameter type of `logPairingAckQueued` only; the real one lives
#     in the BLE manager, which imports CoreBluetooth.
# No test here drives any of those paths, so a stub that drifted would show up as a compile error in EventLogger,
# not as a silently passing assertion. Everything under test — the record type, the event name, the JSON encoding,
# the rate limit and the sheet — is the real product code.
cat > "$work/Sources/LinkUp/HarnessStubs.swift" <<'STUBS'
// Harness-only transcriptions — NOT product source, and not copied from the repo.
import Foundation

public enum FrameType: UInt8, Sendable {
    case msg = 0x01
    case receipt = 0x02
    case bcast = 0x03
    case loc = 0x04
    case friendReq = 0x05
    case friendAck = 0x06
    case friendConfirm = 0x07
}

public struct LinkUpFrame: Equatable, Sendable {
    public let type: FrameType
    public let msgId: Data
    public let hopCount: UInt8
    public let maxHops: UInt8
    public let srcId: Data
    public let dstId: Data
    public let hopTrace: [Data]
    public let receiptAcknowledgedMsgId: Data?

    public init(
        type: FrameType = .msg,
        msgId: Data = Data(),
        hopCount: UInt8 = 0,
        maxHops: UInt8 = 0,
        srcId: Data = Data(),
        dstId: Data = Data(),
        hopTrace: [Data] = [],
        receiptAcknowledgedMsgId: Data? = nil
    ) {
        self.type = type
        self.msgId = msgId
        self.hopCount = hopCount
        self.maxHops = maxHops
        self.srcId = srcId
        self.dstId = dstId
        self.hopTrace = hopTrace
        self.receiptAcknowledgedMsgId = receiptAcknowledgedMsgId
    }
}

public enum LinkUpBLEManager {
    /// Transcribed from `ios/LinkUp/BLE/LinkUpBLEManager.swift:56`.
    public static let maxConcurrentConnections: Int = 4

    public struct PairingDeliveryContext: Equatable, Sendable {
        public let hasIdentifiedLink: Bool
        public let isTransportRunning: Bool
        public let isBackgroundScanMode: Bool
        public let activeSessions: Int
        public var freeSlots: Int {
            max(0, LinkUpBLEManager.maxConcurrentConnections - activeSessions)
        }

        public init(
            hasIdentifiedLink: Bool = false,
            isTransportRunning: Bool = false,
            isBackgroundScanMode: Bool = false,
            activeSessions: Int = 0
        ) {
            self.hasIdentifiedLink = hasIdentifiedLink
            self.isTransportRunning = isTransportRunning
            self.isBackgroundScanMode = isBackgroundScanMode
            self.activeSessions = activeSessions
        }
    }
}
STUBS

cat >> "$work/Sources/LinkUp/HarnessStubs.swift" <<'FIND_STUBS'

// Transcribed from `ios/LinkUp/Signal/RadarDirection.swift` (imports CoreGraphics, which Linux has no Swift
// module for). Three lines, kept literally identical so `FindCompass` behaves as it does on a phone.
public enum RadarDirectionMath {
    public static func normalizeDegrees(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0.0 }
        let rem = degrees.truncatingRemainder(dividingBy: 360.0)
        let positive = rem < 0 ? rem + 360.0 : rem
        if positive >= 360.0 || positive == 0.0 {
            return 0.0
        }
        return positive
    }
}

// Transcribed from `ios/LinkUp/Signal/Radar6.swift` — only the members `FindCompass` reads. `Radar6` itself pulls
// in LOC-FUSE, RADAR-3 and the indoor-fix model, none of which this harness needs; the real `radar6_vectors.json`
// replay lives in `Radar6VectorTests` on a Mac.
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
FIND_STUBS

cat > "$work/Package.swift" <<'MANIFEST'
// swift-tools-version:5.9
import PackageDescription

// The module is named LinkUp on purpose: the test files say `@testable import LinkUp`, exactly as they
// do in ios/LinkUpTests, so no test source is edited to run here.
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
# `UWBFindTokenTests.testReleaseSourcesCarryNoTokenPath` greps the real checkout (it is the release-path claim),
# so it needs to know where the checkout is; the copies in this sandbox are not the repo.
# `UWB_PURE_TAIL=200` when a failure scrolls past the default tail.
LINKUP_REPO_ROOT="$repo_root" swift test 2>&1 | tail -n "${UWB_PURE_TAIL:-40}"
