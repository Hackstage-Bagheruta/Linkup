#!/usr/bin/env bash
# FIND-X-BUTTON-HANG (task aeb2124f): run the Find close-button tests with no Xcode, no simulator and no device.
#
# The reported defect is a UI defect, so this script deliberately proves only the two halves a Linux host can see:
#
#  1. THE NUMBERS. `ios/LinkUp/Views/FindChrome.swift` is Foundation-only on purpose — it holds the tap-target
#     geometry (28 pt glyph vs the 44 pt minimum), the hit test that shows a tap 20 pt off centre missing the
#     shipped X and landing on the fixed one, the teardown delay the fix depends on, and the pin-request cooldown.
#     `FindFriendView` reads the same constants, so the numbers tested are the numbers rendered.
#  2. THE ORDER, read from the product source. `ios/LinkUpTests/FindCloseTests.swift` opens `AppState.swift` and
#     `FindFriendView.swift` and asserts that `stopFind()` publishes the state before deferring the blocking
#     teardown, that the NI invalidate and the CoreMotion stop are NOT on the tap's runloop turn, that the deferred
#     block is generation-guarded, and that every Find chrome button declares the minimum target. The repository root
#     is passed in as LINKUP_REPO_ROOT.
#
# The `find_close` LOG-v1 event is asserted against the REAL `EventLogger.swift` (byte-identical copy plus the two
# harness-only transcriptions it has always needed — see STUBS), so one field tap's four log lines are checked here
# rather than by reading them on a phone.
#
# IT IS NOT A SUBSTITUTE FOR THE MAC LANE. SwiftUI cannot be compiled on Linux, so whether the 44 pt frame is laid
# out, whether the cover dismisses before the teardown blocks, and whether a finger lands where it aims are NOT
# proven here. `FindFriendView.swift`, `RadarView.swift` and `AppState.swift` are only `swiftc -parse`d (the parse
# step at the end), and `docs/ops/FIND-CLOSE-BUTTON.md` §4 names what the Mac lane still has to run.
#
# Usage:  tools/ios/find_close_tests.sh
# Needs:  a `swift` executable (Swift 5.9+) — debug configuration, because the event and the log helper are inside
#         `#if DEBUG`. On Fedora: dnf download swift-lang swift-lang-runtime, rpm2cpio | cpio -id, then export
#         PATH/LD_LIBRARY_PATH/LIBRARY_PATH to that root.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=${TMPDIR:-/tmp}/find-close-$$
trap 'rm -rf "$work"' EXIT

if ! command -v swift >/dev/null 2>&1; then
    echo "FAIL no swift on PATH: install a Swift toolchain, or run FindCloseTests from Xcode" >&2
    exit 2
fi

mkdir -p "$work/Sources/LinkUp" "$work/Tests/LinkUpTests"

# Byte-identical copies of product sources.
product_sources=(
    "ios/LinkUp/Views/FindChrome.swift"
    "ios/LinkUp/Logging/EventLogger.swift"
    # EventLogger's `uwb_sample` helper names `UWBSpikeSampleEvent`, so the spike's event constants come along.
    # Foundation-only; the same file `uwb_spike_pure_tests.sh` copies for the same reason.
    "ios/LinkUp/Radar/UWBSpikeSampleLog.swift"
)
for source in "${product_sources[@]}"; do
    cp "$repo_root/$source" "$work/Sources/LinkUp/"
done

test_sources=(
    "ios/LinkUpTests/FindCloseTests.swift"
)
for source in "${test_sources[@]}"; do
    cp "$repo_root/$source" "$work/Tests/LinkUpTests/"
done

# STUBS — the only file here that is not copied from the repo, transcribed exactly as `uwb_spike_pure_tests.sh` has
# always transcribed it: the two types `EventLogger.swift` borrows from files Linux cannot compile (`FrameType` /
# `LinkUpFrame` from Protocol/FrameCodec.swift, which needs CoreBluetooth; and `LinkUpBLEManager.PairingDeliveryContext`).
# No test here drives those paths, so a stub that drifted would surface as a compile error inside EventLogger.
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

// The module is named LinkUp on purpose: the test file says `@testable import LinkUp`, exactly as it does in
// ios/LinkUpTests, so no test source is edited to run here.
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

cd "$work"
# The source-reading tests need the product files; the harness package only contains copies.
# SWIFT_TEST_FILTER narrows a run to one case, e.g. SWIFT_TEST_FILTER=testTheBlockingTeardownIsNotOnTheTapTurn.
filter_args=()
if [[ -n "${SWIFT_TEST_FILTER:-}" ]]; then
    filter_args=(--filter "$SWIFT_TEST_FILTER")
fi
LINKUP_REPO_ROOT="$repo_root" swift test "${filter_args[@]+"${filter_args[@]}"}" 2>&1 | tail -n 45

# ---------------------------------------------------------------------------------------------------------------
# Parse-check the SwiftUI/AppState half. SwiftUI and UIKit do not exist on Linux, so the most this host can prove is
# that the files still parse — which is what catches a botched edit before CI or a Mac does.
# ---------------------------------------------------------------------------------------------------------------
echo
echo "== swiftc -parse: the files this change touches (parse only, no compilation on Linux) =="
for source in \
    "ios/LinkUp/Views/FindFriendView.swift" \
    "ios/LinkUp/Views/RadarView.swift" \
    "ios/LinkUp/AppState.swift" \
    "ios/LinkUp/Logging/EventLogger.swift"
do
    if swiftc -parse "$repo_root/$source" 2>"$work/parse.err"; then
        echo "  parse OK   $source"
    else
        echo "  PARSE FAIL $source"
        cat "$work/parse.err"
        exit 1
    fi
done
