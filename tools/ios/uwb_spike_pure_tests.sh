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
product_sources=(
    "ios/LinkUp/Radar/UWBSpikeTokenCodec.swift"
    "ios/LinkUp/Radar/UWBSpikeFinding.swift"
    "ios/LinkUp/Radar/UWBSpikeResultsSheet.swift"
    "ios/LinkUp/Radar/UWBSpikeSampleLog.swift"
    "ios/LinkUp/Logging/EventLogger.swift"
)
for source in "${product_sources[@]}"; do
    cp "$repo_root/$source" "$work/Sources/LinkUp/"
done

test_sources=(
    "ios/LinkUpTests/UWBSpikeCodecTests.swift"
    "ios/LinkUpTests/UWBSpikeGateTests.swift"
    "ios/LinkUpTests/UWBSpikeResultsTests.swift"
    "ios/LinkUpTests/UWBSpikeSampleLogTests.swift"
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
swift test 2>&1 | tail -n 40
