#!/usr/bin/env bash
# QR-MUTUAL-SCAN-FALLBACK: run the demo-fallback decision suite without Xcode.
#
# `ios/LinkUpTests/QRMutualScanFallbackTests.swift` imports Foundation, XCTest and nothing else, and so do the three
# app sources it exercises — `QRMutualScanFallback.swift` (the feature), `IdentityCodec.swift` (`QRPayload`,
# `PeerIdentity`) and `BLEConstants.swift` — so the whole suite runs on a Linux box. `AppModels.swift` is deliberately
# NOT copied: `PairedFriend`'s shape is proven by the shared-writer guard (the fallback and the handshake call the same
# `addOrUpdateFriend` with the same four labels), and dragging `RadarPeer` in would pull `ProximityBucket` -> `Cal2Rssi`
# -> the whole Signal layer for no extra certainty.
# Same pattern as `tools/ios/uwb_spike_pure_tests.sh` and `tools/ios/announce_trust_pure_tests.sh`; unlike the latter
# this one needs **no** CryptoKit and no network: nothing in the fallback decision signs or verifies anything, which is
# also why the feature cannot touch the wire.
#
# What it proves (each case names the requirement it pins):
#   * flag OFF => every scan outcome is `.existingPath`, so `handleScannedQRURI` runs the code it runs today;
#   * the flag is OFF when unset (`linkup.qrMutualScanFallback.v1`), not "ON in DEBUG" like the RANGE exchange;
#   * flag ON + a v=2 peer code => the friend's four fields are the ones the code carries (id, name, ik, pk), and the
#     `PairedFriend` they produce equals the one a completed handshake writes;
#   * flag ON still refuses: your own code, a v1 (keyless) code — AUDIT-3's decision stands — a malformed payload, and a
#     key of the wrong length, each with the message the existing path already uses;
#   * an organizer code is left to the existing (AUDIT-2) path, flag or no flag;
#   * source guards: the feature module mentions no frame/relay/BLE/signature surface, and the one insert in AppState
#     calls `addOrUpdateFriend` (the handshake's writer) and does not start the handshake.
#
# It is NOT a substitute for `xcodebuild test`: it cannot see SwiftUI or UIKit, so the Settings > Developer toggle, the
# `handleScannedQRURI` wiring in a compiled `AppState`, and a real two-phone scan are Xcode/device checks (see the
# branch report). `AppState.swift` and `DeveloperView.swift` are `swiftc -parse` only.
#
# Usage:  tools/ios/qr_mutual_scan_fallback_pure_tests.sh
# Needs:  a `swift` executable (Swift 5.9+; verified with 6.3.2).
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=${TMPDIR:-/tmp}/qr-mutual-scan-pure-$$
trap 'rm -rf "$work"' EXIT

if ! command -v swift >/dev/null 2>&1; then
    echo "FAIL no swift on PATH: install a Swift toolchain, or run the XCTest suite in Xcode" >&2
    exit 2
fi

mkdir -p "$work/Sources/LinkUp" "$work/Sources/CoreBluetooth" "$work/Tests/LinkUpTests"

# Byte-identical copies of product sources. Nothing here is edited to make it compile.
product_sources=(
    "ios/LinkUp/Protocol/BLEConstants.swift"
    "ios/LinkUp/Protocol/IdentityCodec.swift"
    "ios/LinkUp/Protocol/QRMutualScanFallback.swift"
)
test_sources=(ios/LinkUpTests/QRMutualScanFallbackTests.swift)

for source in "${product_sources[@]}"; do
    cp "$repo_root/$source" "$work/Sources/LinkUp/"
done
for source in "${test_sources[@]}"; do
    cp "$repo_root/$source" "$work/Tests/LinkUpTests/"
done

# SHIM — the only file here that is not copied from the repo. Linux has no CoreBluetooth, and `BLEConstants`
# constructs three `CBUUID`s; nothing in this pure subset reads them back, so recording the string is enough.
cat > "$work/Sources/CoreBluetooth/CoreBluetooth.swift" <<'SHIM'
// Harness-only shim — NOT product source. Linux has no CoreBluetooth module.
public struct CBUUID: Equatable, Hashable, Sendable, CustomStringConvertible {
    public let uuidString: String
    public init(string: String) { self.uuidString = string }
    public var description: String { uuidString }
}
SHIM

cat > "$work/Package.swift" <<'MANIFEST'
// swift-tools-version:5.9
import PackageDescription

// The module is named LinkUp on purpose: the test file says `@testable import LinkUp`, exactly as it does in
// ios/LinkUpTests, so no test source is edited to run here.
let package = Package(
    name: "LinkUp",
    targets: [
        .target(name: "CoreBluetooth", path: "Sources/CoreBluetooth"),
        .target(name: "LinkUp", dependencies: ["CoreBluetooth"], path: "Sources/LinkUp"),
        .testTarget(name: "LinkUpTests", dependencies: ["LinkUp"], path: "Tests/LinkUpTests"),
    ]
)
MANIFEST

echo "harness: $work"
echo "product sources are byte-identical copies; verify with:"
for source in "${product_sources[@]}"; do
    echo "  sha256sum \"$repo_root/$source\" \"$work/Sources/LinkUp/$(basename "$source")\""
done
echo "not copied (harness-only shim): Sources/CoreBluetooth/CoreBluetooth.swift"
cd "$work"
# The two source guards read the real checkout (they grep AppState.swift and the feature module), so the sandbox copies
# are not enough: `LINKUP_REPO_ROOT` is how the suite finds the repo it is testing.
# `QR_PURE_TAIL=200` when a failure scrolls past the default tail.
LINKUP_REPO_ROOT="$repo_root" swift test 2>&1 | tail -n "${QR_PURE_TAIL:-40}"
