#!/usr/bin/env bash
# CROSS-MODEL REVIEW of fix/pair-ack-stale-bond 9b14579 (task 632ae482): run the identity binder's suite on Linux.
#
# `ios/LinkUp/BLE/CentralPeerBinder.swift` and `ios/LinkUpTests/CentralPeerBinderTests.swift` import Foundation and
# XCTest and nothing else, so the whole suite runs here with no Xcode, no CoreBluetooth and no shims. It exists
# because the review of the FRIEND_ACK fix has one security question — "can a stale bond deliver an ACK to the wrong
# peer?" — whose answer rests on the binder: the binder is what turns a `CBCentral.identifier` (write path) into a
# `user_id`, and it binds ONLY from a frame that was already authenticated as that friend's, at hop 0. That property
# must stay provable on a machine without a phone, and until now his 11 tests only ran under `xcodebuild test`.
#
# What it proves:
#   * a raw/merely decodable write never binds a central to a `user_id` (the hole the first binder draft had);
#   * a relayed (hop > 0) frame never binds, and a verified hop-0 frame does;
#   * the newest authenticated writer wins on one central handle;
#   * a carrier parked before the binding is released when it appears, bounded per central and by age;
#   * `forget`/`removeAll` clear both the binding and anything parked for it.
#
# It is NOT a substitute for `xcodebuild test`: `LinkUpBLEManager.swift` (CoreBluetooth) and `AppState.swift` (UIKit
# neighbours) are only `swiftc -parse`d, and the connect gate the stale-bond fix touches cannot be compiled on Linux
# at all — that half is a code review, not a test run (see docs/ops/REVIEW-pair-ack-stale-bond.md).
#
# Usage:  tools/ios/central_peer_binder_tests.sh
# Needs:  a `swift` executable (Swift 5.9+; verified with 6.3.2).
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=${TMPDIR:-/tmp}/central-peer-binder-$$
trap 'rm -rf "$work"' EXIT

if ! command -v swift >/dev/null 2>&1; then
    echo "FAIL no swift on PATH: install a Swift toolchain, or run the XCTest suite in Xcode" >&2
    exit 2
fi

product_sources=(
    "ios/LinkUp/BLE/CentralPeerBinder.swift"
)
test_sources=(
    "ios/LinkUpTests/CentralPeerBinderTests.swift"
)

for source in "${product_sources[@]}" "${test_sources[@]}"; do
    if [ ! -f "$repo_root/$source" ]; then
        echo "FAIL missing $source: this checkout predates the identity binder (RANGE-CARRIER-RX-PEER)" >&2
        exit 2
    fi
done

mkdir -p "$work/Sources/LinkUp" "$work/Tests/LinkUpTests"
for source in "${product_sources[@]}"; do
    cp "$repo_root/$source" "$work/Sources/LinkUp/"
done
for source in "${test_sources[@]}"; do
    cp "$repo_root/$source" "$work/Tests/LinkUpTests/"
done

cat > "$work/Package.swift" <<'MANIFEST'
// swift-tools-version:5.9
import PackageDescription

// The module is named LinkUp on purpose: the test file says `@testable import LinkUp`, exactly as in ios/LinkUpTests,
// so no test source is edited to run here.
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
echo "not copied: nothing (no shim needed — Foundation only)"
cd "$work"
# `BINDER_PURE_TAIL=200` when a failure scrolls past the default tail.
swift test 2>&1 | tail -n "${BINDER_PURE_TAIL:-30}"
